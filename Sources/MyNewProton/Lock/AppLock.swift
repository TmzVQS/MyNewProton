import AppKit
import CommonCrypto
import Foundation
import LocalAuthentication

/// App lock, in the spirit of Proton Pass: the window content is replaced by a lock
/// screen until the user proves it's them (Touch ID / Apple Watch / Mac password, or
/// a PIN of the app's own).
@MainActor
final class AppLock: ObservableObject {
    static let shared = AppLock()

    enum Method: String, Codable, CaseIterable, Identifiable {
        case none, system, pin
        var id: String { rawValue }
        var label: String {
            switch self {
            case .none: return "Aucun"
            case .system: return "Touch ID, Apple Watch ou mot de passe du Mac"
            case .pin: return "Code PIN de l'appli"
            }
        }
    }

    enum Delay: Int, Codable, CaseIterable, Identifiable {
        case immediately = 0, oneMinute = 60, fiveMinutes = 300, fifteenMinutes = 900, oneHour = 3600, never = -1
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .immediately: return "Dès que l'appli passe en arrière-plan"
            case .oneMinute: return "Après 1 minute d'inactivité"
            case .fiveMinutes: return "Après 5 minutes d'inactivité"
            case .fifteenMinutes: return "Après 15 minutes d'inactivité"
            case .oneHour: return "Après 1 heure d'inactivité"
            case .never: return "Jamais automatiquement"
            }
        }
    }

    struct Settings: Codable, Equatable {
        var method: Method = .system
        var delay: Delay = .fiveMinutes
        var lockOnSleep = true
        var lockOnScreenLock = true
        /// Strict mode: keys leave memory and transfers pause while locked.
        var strict = false
        /// Offer Touch ID on the PIN screen.
        var pinAllowsBiometrics = true
        /// Windows are excluded from screenshots, screen sharing and recordings.
        var hideFromCapture = true
        /// Sign out after this many wrong PINs (0 = never).
        var signOutAfterFailures = 10
    }

    @Published var settings: Settings {
        didSet {
            if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "lockSettings") }
            applyWindowPrivacy()
        }
    }
    @Published private(set) var isLocked: Bool
    @Published private(set) var failedAttempts = 0
    @Published private(set) var cooldownUntil: Date?

    private var lastActivity = Date()
    private var timer: Timer?
    private var monitors: [Any] = []

    private init() {
        let stored = UserDefaults.standard.data(forKey: "lockSettings").flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
        let settings = stored ?? Settings()
        self.settings = settings
        // Locked from the start whenever a method is set.
        isLocked = settings.method != .none && (settings.method != .pin || PinStore.hasPin) && SessionVault.load() != nil
    }

    /// The lock only applies once signed in (nothing to protect before).
    var isEnabled: Bool {
        settings.method != .none && (settings.method != .pin || PinStore.hasPin) && SessionVault.load() != nil
    }

    // MARK: Triggers

    func install() {
        let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel, .mouseMoved]) { [weak self] event in
            self?.lastActivity = Date()
            return event
        }
        if let local { monitors.append(local) }

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if self?.settings.lockOnSleep == true { self?.lock() } }
        }
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if self?.settings.lockOnSleep == true { self?.lock() } }
        }
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if self?.settings.lockOnScreenLock == true { self?.lock() } }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.settings.delay == .immediately { self.lock() }
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.applyWindowPrivacy() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkInactivity() }
        }
        applyWindowPrivacy()
    }

    private func checkInactivity() {
        guard isEnabled, !isLocked, settings.delay != .never, settings.delay != .immediately else { return }
        if Date().timeIntervalSince(lastActivity) >= Double(settings.delay.rawValue) { lock() }
    }

    func applyWindowPrivacy() {
        for window in NSApp.windows {
            window.sharingType = settings.hideFromCapture ? .none : .readOnly
        }
    }

    // MARK: Lock / unlock

    func lock() {
        guard isEnabled, !isLocked else { return }
        isLocked = true
        QuickLookCoordinator.shared.close()
        if settings.strict { AppModel.shared.dropKeys() }
        FinderIntegration.shared.lockChanged(locked: true)
    }

    private func unlocked() {
        isLocked = false
        failedAttempts = 0
        cooldownUntil = nil
        lastActivity = Date()
        AppModel.shared.afterUnlock()
        FinderIntegration.shared.lockChanged(locked: false)
    }

    /// Touch ID / Apple Watch / Mac password, through LocalAuthentication.
    func unlockWithSystem() {
        let context = LAContext()
        context.localizedCancelTitle = "Annuler"
        let policy: LAPolicy = settings.method == .pin ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error) else { return }
        context.evaluatePolicy(policy, localizedReason: "déverrouiller MyNewProton") { success, _ in
            Task { @MainActor in if success { self.unlocked() } }
        }
    }

    var biometricsAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    /// Returns false on a wrong PIN.
    func unlock(pin: String) -> Bool {
        if let until = cooldownUntil, until > Date() { return false }
        if PinStore.verify(pin) {
            unlocked()
            return true
        }
        failedAttempts += 1
        if failedAttempts >= 5 {
            cooldownUntil = Date().addingTimeInterval(Double(min(300, 15 * (1 << min(failedAttempts - 5, 4)))))
        }
        if settings.signOutAfterFailures > 0, failedAttempts >= settings.signOutAfterFailures {
            failedAttempts = 0
            cooldownUntil = nil
            isLocked = false
            AppModel.shared.signOut(reason: "Trop d'essais de code PIN : la session a été fermée par sécurité.")
        }
        return false
    }

    /// Called when the user turns the lock on or changes the method.
    func enable(_ method: Method) {
        settings.method = method
    }

    func forgetForSignOut() {
        isLocked = false
        failedAttempts = 0
    }
}

/// The PIN is never stored: only a salted PBKDF2-SHA256 hash, in the Keychain.
enum PinStore {
    private static let account = "pin-hash"
    private static let rounds: UInt32 = 310_000

    static var hasPin: Bool { Keychain.read(account) != nil }

    static func set(_ pin: String) {
        var salt = Data(count: 16)
        _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        Keychain.write(account, salt + derive(pin, salt: salt))
    }

    static func remove() { Keychain.delete(account) }

    static func verify(_ pin: String) -> Bool {
        guard let stored = Keychain.read(account), stored.count == 48 else { return false }
        let salt = stored.prefix(16)
        let expected = stored.suffix(32)
        let actual = derive(pin, salt: Data(salt))
        // constant-time comparison
        let a = [UInt8](actual), b = [UInt8](expected)
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in 0..<a.count { difference |= a[index] ^ b[index] }
        return difference == 0
    }

    private static func derive(_ pin: String, salt: Data) -> Data {
        var out = Data(count: 32)
        let password = Array(pin.utf8)
        _ = out.withUnsafeMutableBytes { outBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     password.map { Int8(bitPattern: $0) }, password.count,
                                     saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                                     outBytes.bindMemory(to: UInt8.self).baseAddress, 32)
            }
        }
        return out
    }
}
