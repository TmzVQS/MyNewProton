import Combine
import SwiftUI

/// Shown instead of the app's content while it is locked. Nothing of the Drive is
/// rendered behind it (so nothing leaks into Mission Control or the window snapshot).
struct LockView: View {
    @ObservedObject var lock = AppLock.shared
    @State private var pin = ""
    @State private var shake = false
    @State private var now = Date()
    @FocusState private var pinFocused: Bool
    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Theme.gradient.opacity(0.95).ignoresSafeArea()
            VStack(spacing: 22) {
                ZStack {
                    Circle().fill(.white.opacity(0.15)).frame(width: 96, height: 96)
                    Image(systemName: "lock.fill")
                        .font(.system(size: 40, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(spacing: 6) {
                    Text("MyNewProton est verrouillé")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.8))
                }

                if lock.settings.method == .pin {
                    pinField
                }

                if lock.settings.method == .system || (lock.settings.method == .pin && lock.settings.pinAllowsBiometrics && lock.biometricsAvailable) {
                    Button {
                        lock.unlockWithSystem()
                    } label: {
                        Label(lock.settings.method == .pin ? "Utiliser Touch ID" : "Déverrouiller",
                              systemImage: lock.biometricsAvailable ? "touchid" : "key.fill")
                            .font(.body.weight(.semibold))
                            .padding(.horizontal, 22).padding(.vertical, 10)
                            .background(.white, in: Capsule())
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(lock.settings.method == .system ? .defaultAction : nil)
                }

                if let until = lock.cooldownUntil, until > now {
                    Text("Trop d'essais. Réessayez dans \(Int(until.timeIntervalSince(now)) + 1) s.")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                }
            }
            .padding(40)
        }
        .onReceive(ticker) { now = $0 }
        .onAppear {
            pinFocused = true
            if lock.settings.method == .system, ProcessInfo.processInfo.environment["MNP_NO_AUTOUNLOCK"] == nil { lock.unlockWithSystem() }
        }
    }

    private var subtitle: String {
        switch lock.settings.method {
        case .pin: return "Saisissez votre code PIN"
        default: return lock.biometricsAvailable ? "Touch ID, Apple Watch ou mot de passe du Mac" : "Mot de passe du Mac ou Apple Watch"
        }
    }

    private var pinField: some View {
        VStack(spacing: 10) {
            SecureField("Code PIN", text: $pin)
                .textFieldStyle(.plain)
                .font(.system(size: 22, weight: .medium, design: .rounded))
                .multilineTextAlignment(.center)
                .padding(.vertical, 10)
                .frame(width: 220)
                .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.white)
                .focused($pinFocused)
                .offset(x: shake ? -8 : 0)
                .animation(.spring(response: 0.2, dampingFraction: 0.2), value: shake)
                .onSubmit(submit)
                .disabled((lock.cooldownUntil ?? .distantPast) > now)
            if lock.failedAttempts > 0 {
                Text(lock.failedAttempts == 1 ? "Code incorrect" : "Code incorrect (\(lock.failedAttempts) essais)")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
    }

    private func submit() {
        guard !pin.isEmpty else { return }
        if !lock.unlock(pin: pin) {
            shake.toggle()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { shake.toggle() }
        }
        pin = ""
    }
}
