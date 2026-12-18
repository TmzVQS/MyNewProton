import SwiftUI

struct RootView: View {
    @ObservedObject var model = AppModel.shared
    @ObservedObject var lock = AppLock.shared

    var body: some View {
        ZStack {
            if lock.isLocked {
                LockView()
                    .transition(.opacity)
            } else {
                content
                    .transition(.opacity)
            }
            if let toast = model.toast, !lock.isLocked {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
                        .padding(.bottom, 24)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: lock.isLocked)
        .animation(.spring(response: 0.35), value: model.toast)
        .frame(minWidth: 820, minHeight: 520)
        .tint(Theme.accent)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .launching:
            ProgressView().controlSize(.large)
        case .signedOut, .waitingForBrowser:
            SignInView()
        case .loadingAccount:
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text("Déverrouillage de vos clés…").foregroundStyle(.secondary)
            }
        case .ready:
            MainView()
        case .failed(let message):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(.orange)
                Text(message).multilineTextAlignment(.center).frame(maxWidth: 420)
                HStack {
                    if model.isSignedIn || !Keychain.isAvailable {
                        Button("Réessayer") { model.retry() }.keyboardShortcut(.defaultAction)
                        Button("Se déconnecter") { model.signOut() }
                    } else {
                        Button("Se connecter") { model.signIn() }.keyboardShortcut(.defaultAction)
                    }
                }
            }
            .padding(40)
        }
    }
}

struct SignInView: View {
    @ObservedObject var model = AppModel.shared

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Theme.gradient
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 54, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("MyNewProton")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Votre Drive chiffré, dans une vraie app Mac.\nVerrouillée, sans mouchard.")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.9))
                    VStack(alignment: .leading, spacing: 10) {
                        feature("checkmark.shield", "Chiffrement de bout en bout, fait sur ce Mac")
                        feature("touchid", "Verrouillage par Touch ID ou code PIN")
                        feature("eye.slash", "Aucune télémétrie, aucun rapport envoyé")
                        feature("arrow.triangle.2.circlepath", "Synchronisation et transferts en arrière-plan")
                    }
                    .padding(.top, 8)
                }
                .padding(44)
            }
            .frame(width: 400)

            VStack(spacing: 22) {
                Spacer()
                switch model.phase {
                case .waitingForBrowser:
                    ProgressView().controlSize(.large)
                    Text("Connectez-vous dans votre navigateur")
                        .font(.title2.weight(.semibold))
                    Text("La page de connexion Proton s'est ouverte. Une fois connecté, revenez ici : l'appli prend la suite toute seule.\nVous pourrez ensuite vous déconnecter du navigateur.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 380)
                    HStack {
                        Button("Rouvrir la page") { model.signIn() }
                        Button("Annuler") { model.cancelSignIn() }
                    }
                default:
                    Text("Bienvenue")
                        .font(.largeTitle.weight(.bold))
                    Text("Connectez-vous à votre compte Proton depuis votre navigateur : votre mot de passe n'est jamais saisi dans cette appli.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 380)
                    Button {
                        model.signIn()
                    } label: {
                        Text("Se connecter avec le navigateur")
                            .font(.body.weight(.semibold))
                            .frame(width: 280)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                }
                Spacer()
                Text("Ceci est une application tierce, non officielle, qui n'est pas prise en charge par Proton.")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 18)
            }
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity)
        }
    }

    private func feature(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 22)
            Text(text)
        }
        .foregroundStyle(.white)
        .font(.callout.weight(.medium))
    }
}
