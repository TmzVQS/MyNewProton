import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @ObservedObject var lock = AppLock.shared

    var body: some View {
        if lock.isLocked {
            VStack(spacing: 12) {
                Image(systemName: "lock.fill").font(.system(size: 34)).foregroundStyle(Theme.accent)
                Text("MyNewProton est verrouillé").font(.headline)
                Text("Déverrouillez l'appli pour modifier les réglages.").foregroundStyle(.secondary)
                Button("Ouvrir MyNewProton") { openMainWindow() }
            }
            .frame(width: 560, height: 260)
        } else {
            tabs
        }
    }

    private var tabs: some View {
        TabView {
            SecuritySettings().tabItem { Label("Sécurité", systemImage: "lock.shield") }
            GeneralSettings().tabItem { Label("Général", systemImage: "gearshape") }
            PrivacySettings().tabItem { Label("Confidentialité", systemImage: "hand.raised") }
            AccountSettings().tabItem { Label("Compte", systemImage: "person.crop.circle") }
        }
        .frame(width: 560)
        .tint(Theme.accent)
    }
}

struct SecuritySettings: View {
    @ObservedObject var lock = AppLock.shared
    @State private var newPin = ""
    @State private var confirmPin = ""
    @State private var pinMessage: String?

    var body: some View {
        Form {
            Section {
                Picker("Verrouiller l'appli avec", selection: Binding(get: { lock.settings.method }, set: { method in
                    if method == .pin, !PinStore.hasPin { pinMessage = "Choisissez d'abord un code PIN ci-dessous." }
                    lock.settings.method = method
                })) {
                    ForEach(AppLock.Method.allCases) { Text($0.label).tag($0) }
                }
                if lock.settings.method == .pin {
                    HStack {
                        SecureField(PinStore.hasPin ? "Nouveau code PIN" : "Code PIN (4 chiffres ou plus)", text: $newPin).frame(width: 170)
                        SecureField("Confirmer", text: $confirmPin).frame(width: 120)
                        Button(PinStore.hasPin ? "Changer" : "Enregistrer") { savePin() }
                            .disabled(newPin.count < 4 || newPin != confirmPin)
                    }
                    Toggle("Proposer aussi Touch ID", isOn: $lock.settings.pinAllowsBiometrics)
                        .disabled(!lock.biometricsAvailable)
                    Picker("Après des codes erronés", selection: $lock.settings.signOutAfterFailures) {
                        Text("Ne rien faire de plus").tag(0)
                        Text("Se déconnecter après 10 essais").tag(10)
                        Text("Se déconnecter après 5 essais").tag(5)
                    }
                }
                if let pinMessage { Text(pinMessage).font(.caption).foregroundStyle(.orange) }
            } header: { Text("Verrouillage") }

            Section {
                Picker("Verrouiller automatiquement", selection: $lock.settings.delay) {
                    ForEach(AppLock.Delay.allCases) { Text($0.label).tag($0) }
                }
                Toggle("À la mise en veille du Mac ou de l'écran", isOn: $lock.settings.lockOnSleep)
                Toggle("Quand l'écran du Mac est verrouillé", isOn: $lock.settings.lockOnScreenLock)
            } header: { Text("Quand") }
                .disabled(lock.settings.method == .none)

            Section {
                Toggle(isOn: $lock.settings.strict) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Verrouillage strict")
                        Text("Une fois verrouillée, l'appli efface vos clés de la mémoire et met en pause transferts et synchronisation jusqu'au déverrouillage. Sinon, seuls l'affichage est bloqué et les transferts continuent.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $lock.settings.hideFromCapture) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Masquer les fenêtres des captures et du partage d'écran")
                        Text("Captures d'écran, enregistrements et visioconférences voient une fenêtre vide.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("Protection") }
        }
        .formStyle(.grouped)
        .frame(height: 560)
    }

    private func savePin() {
        guard newPin.count >= 4, newPin == confirmPin else { return }
        PinStore.set(newPin)
        newPin = ""; confirmPin = ""
        pinMessage = "Code PIN enregistré."
        lock.settings.method = .pin
    }
}

struct GeneralSettings: View {
    @AppStorage("parallelTransfers") private var parallel = 3
    @ObservedObject private var finder = FinderIntegration.shared
    @AppStorage("keepInMenuBar") private var keepInMenuBar = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section {
                Toggle("Ouvrir à l'ouverture de session", isOn: Binding(get: { launchAtLogin }, set: { value in
                    do {
                        if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        launchAtLogin = value
                    } catch {
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }))
                Toggle("Continuer dans la barre des menus quand la fenêtre est fermée", isOn: $keepInMenuBar)
            } header: { Text("Démarrage") }
            Section {
                Stepper("Transferts simultanés : \(parallel)", value: $parallel, in: 1...6)
            } header: { Text("Transferts") }
            Section {
                Toggle("Afficher MyNewProton dans le Finder", isOn: Binding(
                    get: { finder.state != .off },
                    set: { on in
                        if on { finder.enable() } else { Task { await finder.disable() } }
                    }))
                .disabled(finder.state == .working)
                if finder.state != .off {
                    Toggle("Le verrouillage de l'appli bloque aussi le Finder", isOn: $finder.followsLock)
                    if finder.followsLock {
                        Text("Appli verrouillée ou fermée : l'emplacement disparaît du Finder et ses copies locales sont effacées du disque. Il revient au déverrouillage.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    finderStatus
                }
            } header: {
                Text("Finder")
            } footer: {
                Text("Vos fichiers apparaissent sous « Emplacements » ; ils ne sont téléchargés qu'à l'ouverture et peuvent être libérés à tout moment (clic droit → Supprimer le téléchargement). Une suppression dans le Finder envoie l'élément dans la corbeille du Drive.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 520)
    }

    @ViewBuilder private var finderStatus: some View {
        switch finder.state {
        case .working:
            HStack { ProgressView().controlSize(.small); Text("Préparation…").foregroundStyle(.secondary) }
        case .waitingForActivation:
            VStack(alignment: .leading, spacing: 6) {
                Label("À autoriser une fois : dans la fenêtre du Finder, cliquez sur « Activer ».", systemImage: "hand.tap")
                Button("Ouvrir dans le Finder") { finder.openInFinder() }
            }
        case .needsSignIn:
            VStack(alignment: .leading, spacing: 6) {
                Label("Le Finder a besoin de sa propre connexion à Proton.", systemImage: "person.badge.key")
                Button("Se connecter avec le navigateur") { finder.startSignIn() }
            }
        case .waitingForBrowser:
            HStack { ProgressView().controlSize(.small); Text("Validez la connexion du Finder dans votre navigateur…").foregroundStyle(.secondary) }
        case .on:
            HStack {
                Label("Actif", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Spacer()
                Button("Ouvrir dans le Finder") { finder.openInFinder() }
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .off:
            EmptyView()
        }
    }
}

struct PrivacySettings: View {
    @AppStorage("diagnosticsEnabled") private var diagnostics = false
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    privacyLine("network", "L'appli ne parle qu'aux serveurs de Proton (*.proton.me). Toute autre adresse est refusée par le code.")
                    privacyLine("chart.bar.xaxis", "Aucune télémétrie, statistique ni rapport de plantage : les métriques prévues par le SDK sont jetées.")
                    privacyLine("tag", "Seule information envoyée en plus de vos requêtes : l'identifiant de l'appli exigé par Proton (external-drive-mynewproton@\(Config.version)).")
                    privacyLine("key", "Votre mot de passe n'est jamais saisi ici. La session et la clé de déchiffrement restent dans le Trousseau du Mac.")
                    privacyLine("internaldrive", "Pas de cache sur disque : noms de fichiers et vignettes restent en mémoire. La file de transferts et l'état de synchro sont chiffrés (AES-256).")
                    privacyLine("trash.slash", "Les fichiers ouverts ou prévisualisés sont déchiffrés dans un dossier temporaire privé, vidé au verrouillage strict, à la déconnexion et au lancement.")
                }
                .padding(.vertical, 4)
            } header: { Text("Ce que fait l'appli") }

            Section {
                Toggle(isOn: $diagnostics) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Journal de diagnostic en mémoire")
                        Text("Désactivé par défaut. Ne contient ni noms de fichiers ni adresses, n'est jamais écrit sur le disque ni envoyé.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .onChange(of: diagnostics) { _, value in Log.enabled = value; if !value { Log.clear() } }
                if diagnostics {
                    HStack {
                        Button(copied ? "Copié" : "Copier le journal") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(Log.snapshot(), forType: .string)
                            copied = true
                        }
                        Button("Effacer") { Log.clear() }
                    }
                }
            } header: { Text("Diagnostic") }
        }
        .formStyle(.grouped)
        .frame(height: 470)
    }

    private func privacyLine(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(Theme.accent).frame(width: 20)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct AccountSettings: View {
    @ObservedObject var model = AppModel.shared

    var body: some View {
        Form {
            Section {
                if let profile = model.profile {
                    LabeledContent("Nom", value: profile.displayName)
                    LabeledContent("Adresse", value: profile.email)
                    if profile.maxSpace > 0 {
                        LabeledContent("Espace utilisé", value: "\(Format.size(profile.usedSpace)) sur \(Format.size(profile.maxSpace))")
                    }
                } else {
                    Text("Non connecté").foregroundStyle(.secondary)
                }
            } header: { Text("Compte Proton") }
            Section {
                Text("Cette session apparaît dans votre compte Proton (Paramètres › Sécurité › Sessions) : vous pouvez la révoquer à distance si vous perdez ce Mac.")
                    .font(.callout).foregroundStyle(.secondary)
                if model.profile != nil {
                    Button("Se déconnecter et effacer les données locales", role: .destructive) { model.signOut() }
                }
            } header: { Text("Session") }
            Section {
                Text("MyNewProton \(Config.version) — application tierce, non officielle, qui n'est pas prise en charge par Proton. Elle utilise le SDK Proton Drive publié par Proton (licence MIT).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 360)
    }
}
