import Foundation

/// Diagnostics that never leave the Mac and are off by default.
///
/// - Nothing is sent anywhere: there is no analytics, crash reporter or metrics
///   endpoint in this app, and the SDK's metric callback is a no-op.
/// - Messages must not contain file or folder names, e-mail addresses or tokens:
///   call sites log kinds of events and counts, never content.
/// - When the user turns diagnostics on (Réglages › Confidentialité), messages go
///   to a small in-memory ring that can be copied from the settings window. They
///   are never written to disk.
enum Log {
    nonisolated(unsafe) static var enabled = UserDefaults.standard.bool(forKey: "diagnosticsEnabled")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var ring: [String] = []
    private static let capacity = 400

    static func info(_ message: @autoclosure () -> String) { write("ℹ︎", message()) }
    static func error(_ message: @autoclosure () -> String) { write("✗", message()) }

    private static func write(_ level: String, _ message: String) {
        guard enabled else { return }
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(level) \(message)"
        lock.lock(); defer { lock.unlock() }
        ring.append(line)
        if ring.count > capacity { ring.removeFirst(ring.count - capacity) }
    }

    static func snapshot() -> String {
        lock.lock(); defer { lock.unlock() }
        return ring.joined(separator: "\n")
    }

    static func clear() {
        lock.lock(); defer { lock.unlock() }
        ring.removeAll()
    }
}
