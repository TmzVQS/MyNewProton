import AppKit
import Combine
import Foundation
import ProtonDriveSDK

/// Central state: session, keys, Drive client, and the services built on it.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    enum Phase: Equatable {
        case launching
        case signedOut
        case waitingForBrowser(URL)
        case loadingAccount
        case ready
        case failed(String)
    }

    @Published private(set) var phase: Phase = .launching
    @Published private(set) var profile: AccountProfile?
    @Published private(set) var drive: DriveService?
    /// Parent folders whose content changed remotely (from Drive events), with a counter
    /// so views can react even when the same folder changes twice.
    @Published private(set) var remoteChanges: (folders: Set<String>, tick: Int) = ([], 0)
    @Published var toast: String?

    let lock = AppLock.shared
    lazy var transfers = TransferManager(model: self)
    lazy var sync = SyncEngine(model: self)

    private var signInTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var eventCursor: String?

    private init() {}

    var isSignedIn: Bool { SessionVault.load() != nil }

    // MARK: Launch

    func launch() {
        Config.wipeScratch()
        guard Keychain.isAvailable else {
            phase = .failed("MyNewProton n'a pas eu accès à son élément du Trousseau. Relancez l'appli et cliquez sur « Toujours autoriser » (votre mot de passe de session Mac).")
            return
        }
        guard let stored = SessionVault.load() else {
            phase = .signedOut
            return
        }
        Task {
            await configureApi(tokens: stored.tokens)
            if lock.isLocked && lock.settings.strict {
                // Keys are only loaded once the user has unlocked the app.
                phase = .loadingAccount
                return
            }
            await loadAccount()
        }
    }

    private func configureApi(tokens: SessionTokens?) async {
        await ApiClient.shared.configure(tokens: tokens, onTokensChanged: { tokens in
            SessionVault.updateTokens(tokens)
        }, onSessionLost: {
            Task { @MainActor in
                AppModel.shared.signOut(reason: "La session a expiré ou a été révoquée. Reconnectez-vous.")
            }
        })
    }

    /// Unlocks the keys and starts the Drive client.
    private var isLoadingAccount = false

    func loadAccount() async {
        // Unlocking during launch must not start a second load (double watchers, double sync).
        guard !isLoadingAccount, drive == nil else { return }
        guard let stored = SessionVault.load() else { phase = .signedOut; return }
        isLoadingAccount = true
        defer { isLoadingAccount = false }
        phase = .loadingAccount
        do {
            let (ring, profile) = try await AccountKeyring.load(keyPassword: stored.keyPassword)
            let drive = try await DriveService.start(keyring: ring)
            self.profile = profile
            self.drive = drive
            phase = .ready
            startEventWatcher()
            transfers.resumeAfterLaunch()
            sync.start()
            FinderIntegration.shared.resume()
            if SelfTest.requested, !SelfTest.started { SelfTest.started = true; Task { await SelfTest.run() } }
        } catch let error as ApiError where error.status == 401 {
            signOut(reason: "La session n'est plus valide. Reconnectez-vous.")
        } catch {
            Log.error("Chargement du compte : \(type(of: error))")
            phase = .failed(error.localizedDescription)
        }
    }

    func retry() {
        if !Keychain.isAvailable {
            Keychain.retry()
            launch()
            return
        }
        Task { await loadAccount() }
    }

    func refreshProfile() async {
        guard let stored = SessionVault.load(), drive != nil else { return }
        if let (_, profile) = try? await AccountKeyring.load(keyPassword: stored.keyPassword) {
            self.profile = profile
        }
    }

    // MARK: Sign-in / sign-out

    func signIn() {
        signInTask?.cancel()
        signInTask = Task {
            do {
                await configureApi(tokens: nil)
                let pending = try await WebSignIn.start()
                phase = .waitingForBrowser(pending.url)
                NSWorkspace.shared.open(pending.url)
                let session = try await WebSignIn.wait(for: pending)
                SessionVault.save(session)
                await ApiClient.shared.setTokens(session.tokens)
                await loadAccount()
            } catch is CancellationError {
                // replaced by a new attempt or cancelled by the user
            } catch {
                if case .waitingForBrowser = phase { phase = .failed(error.localizedDescription) }
                else if phase != .ready { phase = .failed(error.localizedDescription) }
            }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        phase = .signedOut
    }

    func signOut(reason: String? = nil) {
        let hadSession = SessionVault.load() != nil
        signInTask?.cancel()
        eventTask?.cancel()
        transfers.cancelAll(forget: true)
        sync.stop(forget: true)
        drive = nil
        profile = nil
        Task {
            // The Finder location goes first: the extension revokes its own session.
            await FinderIntegration.shared.disable()
            if hadSession { await WebSignIn.revoke() }
            await ApiClient.shared.setTokens(nil)
        }
        SessionVault.delete()
        SecureStore.eraseAll()
        Config.wipeScratch()
        eventCursor = nil
        phase = reason.map { .failed($0) } ?? .signedOut
    }

    // MARK: Strict lock

    /// Strict lock: the unlocked keys and the Drive client leave memory, transfers
    /// and sync pause until the next unlock.
    func dropKeys() {
        eventTask?.cancel()
        transfers.suspendForLock()
        sync.stop(forget: false)
        drive = nil
        Config.wipeScratch()
        if phase == .ready { phase = .loadingAccount }
    }

    func afterUnlock() {
        if drive == nil, SessionVault.load() != nil {
            Task { await loadAccount() }
        }
    }

    // MARK: Remote events

    private func startEventWatcher() {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            var delay: UInt64 = 1
            while !Task.isCancelled {
                guard let self, let drive = self.drive else { return }
                do {
                    let result = try await drive.events(scope: drive.rootFolder.scopeId, cursor: self.eventCursor)
                    var folders = Set<String>()
                    var lost = false
                    for event in result.events {
                        switch event.kind {
                        case .nodeUpdated(let node, let parent, _, _):
                            folders.insert(parent?.sdkCompatibleIdentifier ?? node.sdkCompatibleIdentifier)
                        case .nodeDeleted(_, let parent):
                            if let parent { folders.insert(parent.sdkCompatibleIdentifier) }
                        case .continuityLost, .scopeAccessLost:
                            lost = true
                        case .sharedWithMeUpdated:
                            folders.insert("shared-with-me")
                        case .cursorAdvanced:
                            break
                        }
                    }
                    let hadCursor = self.eventCursor != nil
                    self.eventCursor = result.cursor
                    if lost { folders.insert("*") }
                    if hadCursor, !folders.isEmpty {
                        self.remoteChanges = (folders, self.remoteChanges.tick + 1)
                        self.sync.remoteChanged(folders: folders)
                        FinderIntegration.shared.remoteChanged()
                    }
                    delay = 1
                } catch {
                    delay = min(delay * 2, 8)
                }
                // Proton asks clients to use events rather than polling the tree; the events
                // endpoint itself is read every 30 s (90 s when the window is not in front).
                let seconds: UInt64 = (NSApp.isActive ? 30 : 90) * delay
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            }
        }
    }

    /// Asks for a quick event check (after an action of ours, or when the app comes to front).
    func pokeEvents() {
        guard drive != nil else { return }
        startEventWatcher()
    }

    func notifyLocalChange(folders: Set<String>) {
        remoteChanges = (folders, remoteChanges.tick + 1)
    }

    func showToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if toast == text { toast = nil }
        }
    }
}
