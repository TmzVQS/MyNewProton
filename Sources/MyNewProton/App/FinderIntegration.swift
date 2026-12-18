import AppKit
import FileProvider
import Foundation

/// "MyNewProton" in the Finder sidebar (File Provider). Off until turned on in the settings.
///
/// The extension gets a session of its own (one more sign-in in the browser, as Proton does
/// not let a session made for an app be duplicated), handed over through an XPC link that
/// only accepts this app. macOS asks the user once to allow the location
/// (Activer button in the Finder). When the app locks, the location is disconnected too.
@MainActor
final class FinderIntegration: ObservableObject {
    static let shared = FinderIntegration()

    enum State: Equatable {
        case off
        case working
        case waitingForActivation
        case needsSignIn
        case waitingForBrowser
        case on
        case failed(String)
    }

    @Published private(set) var state: State = .off
    @Published var followsLock: Bool = UserDefaults.standard.object(forKey: "finderFollowsLock") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(followsLock, forKey: "finderFollowsLock")
            applyLockState()
        }
    }

    private(set) var enabled: Bool = UserDefaults.standard.bool(forKey: "finderEnabled") {
        didSet { UserDefaults.standard.set(enabled, forKey: "finderEnabled") }
    }
    private var handoffTask: Task<Void, Never>?
    private var isFailed: Bool { if case .failed = state { return true }; return false }
    private var manager: NSFileProviderManager? { NSFileProviderManager(for: FinderLink.domain) }

    // MARK: Turning on and off

    func enable() {
        enabled = true
        UserDefaults.standard.set(true, forKey: "finderFirstSignInPending")
        state = .working
        handoffTask?.cancel()
        handoffTask = Task {
            do {
                try await NSFileProviderManager.add(FinderLink.domain)
            } catch {
                state = .failed(error.localizedDescription)
                return
            }
            await handOverSession(interactive: true)
        }
    }

    func disable() async {
        handoffTask?.cancel()
        enabled = false
        state = .working
        _ = await call { (control, reply: @escaping (Bool) -> Void) in control.forget { reply(true) } }
        // Removes the location and the local copies it holds.
        _ = try? await NSFileProviderManager.remove(FinderLink.domain, mode: .removeAll)
        state = .off
    }

    /// At launch, once the account is loaded.
    func resume() {
        guard enabled else { return }
        if state != .off, !isFailed { return }
        handoffTask?.cancel()
        if shouldBlock {
            // Locked at launch: the location stays closed until unlock.
            state = .on
            Task { await Self.closeLocation() }
            return
        }
        state = .working
        handoffTask = Task {
            await openLocation()
            // Turned on but the first sign-in was never completed: ask again.
            await handOverSession(interactive: UserDefaults.standard.bool(forKey: "finderFirstSignInPending"))
        }
    }

    /// Waits for the extension (macOS starts it once the user has allowed the location),
    /// then gives it a session if it has none: with `interactive`, through the browser.
    private func handOverSession(interactive: Bool = false) async {
        let deadline = Date().addingTimeInterval(600)
        var hasSession: Bool?
        while !Task.isCancelled, Date() < deadline {
            hasSession = await call { (control, reply: @escaping (Bool) -> Void) in control.status(reply: reply) }
            if hasSession != nil { break }
            if state != .waitingForActivation { state = .waitingForActivation }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
        }
        guard let hasSession, !Task.isCancelled else { return }
        if hasSession {
            ready()
        } else if interactive {
            await signInExtension()
        } else {
            state = .needsSignIn
        }
    }

    /// Opens Proton's sign-in page for the extension's session.
    func signInExtension() async {
        state = .waitingForBrowser
        do {
            let pending = try await WebSignIn.start()
            NSWorkspace.shared.open(pending.url)
            let session = try await WebSignIn.wait(for: pending)
            let data = try JSONEncoder().encode(session)
            let installed = await call { (control, reply: @escaping (Bool) -> Void) in control.install(session: data, reply: reply) } ?? false
            if installed {
                NSApp.activate(ignoringOtherApps: true)
                ready()
            } else {
                state = .failed("L'extension Finder n'a pas pu enregistrer sa session.")
            }
        } catch is CancellationError {
            state = .needsSignIn
        } catch {
            Log.error("Finder : connexion (\(type(of: error)))")
            state = .failed(error.localizedDescription)
        }
    }

    private func ready() {
        UserDefaults.standard.removeObject(forKey: "finderFirstSignInPending")
        state = .on
        manager?.signalEnumerator(for: .workingSet) { _ in }
        manager?.signalEnumerator(for: .rootContainer) { _ in }
    }

    func startSignIn() {
        handoffTask?.cancel()
        handoffTask = Task { await signInExtension() }
    }

    // MARK: Lock, events

    /// Whether the Finder location must be closed now: the app lock is on and locked.
    private var shouldBlock: Bool {
        followsLock && AppLock.shared.isEnabled && AppLock.shared.isLocked
    }

    func lockChanged(locked: Bool) {
        applyLockState()
    }

    /// While the app is locked, the location is removed from the Finder with its local copies
    /// (only changes not yet sent are kept aside by macOS); it comes back at unlock.
    /// A mere "disconnect" would leave downloaded files and names readable on disk.
    func applyLockState() {
        guard enabled else { return }
        let block = shouldBlock
        Task {
            if block {
                await Self.closeLocation()
            } else {
                await openLocation()
            }
        }
    }

    nonisolated static func closeLocation() async {
        let domains = (try? await NSFileProviderManager.domains()) ?? []
        guard domains.contains(where: { $0.identifier == FinderLink.domain.identifier }) else { return }
        _ = try? await NSFileProviderManager.remove(FinderLink.domain, mode: .preserveDirtyUserData)
    }

    func openLocation() async {
        let domains = (try? await NSFileProviderManager.domains()) ?? []
        if !domains.contains(where: { $0.identifier == FinderLink.domain.identifier }) {
            do { try await NSFileProviderManager.add(FinderLink.domain) } catch {
                state = .failed(error.localizedDescription)
                return
            }
        }
        if state == .on { ready() }
    }

    /// On quit: with the lock on, the location stays closed until the app is opened and unlocked.
    func closeForQuit() {
        guard enabled, followsLock, AppLock.shared.isEnabled else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await Self.closeLocation()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
    }

    /// Called when the app saw changes on the Drive: the extension reads the events itself.
    func remoteChanged() {
        guard enabled, state == .on else { return }
        manager?.signalEnumerator(for: .workingSet) { _ in }
    }

    func openInFinder() {
        manager?.getUserVisibleURL(for: .rootContainer) { url, _ in
            guard let url else { return }
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        }
    }

    // MARK: XPC

    /// One call to the extension; nil when it cannot be reached or does not answer within 15 s.
    private func call<T>(_ invoke: @escaping (FinderControl, @escaping (T) -> Void) -> Void) async -> T? {
        guard let manager else { return nil }
        let service: NSFileProviderService? = await withCheckedContinuation { done in
            manager.getService(named: FinderLink.serviceName, for: .rootContainer) { service, _ in done.resume(returning: service) }
        }
        guard let service else { return nil }
        let connection: NSXPCConnection? = await withCheckedContinuation { done in
            service.getFileProviderConnection { connection, _ in done.resume(returning: connection) }
        }
        guard let connection else { return nil }
        connection.remoteObjectInterface = NSXPCInterface(with: FinderControl.self)
        connection.setCodeSigningRequirement(FinderLink.peerRequirement(for: FinderLink.extensionIdentifier))
        connection.resume()
        defer { connection.invalidate() }
        return await withCheckedContinuation { (done: CheckedContinuation<T?, Never>) in
            let once = Once(done)
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in once.resume(nil) }) as? FinderControl else {
                once.resume(nil)
                return
            }
            invoke(proxy) { once.resume($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { once.resume(nil) }
        }
    }
}

private final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
    func resume(_ value: T?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
