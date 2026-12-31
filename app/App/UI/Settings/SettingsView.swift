// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — fenêtre Réglages (⌘,), refonte du 12/12 : la scène `Settings` standard de macOS,
// sept onglets à icônes dans la barre d'outils (Général, Tunnel, Profil, Maison, Surveillance, Barre
// des menus, Avancé), un formulaire groupé par onglet. Profil (15/12) : l'état du fichier
// `profile.conf`, qui porte les valeurs de l'installation (il s'édite dans le fichier, pas ici).
// Règle de la consigne du 30/11 : un réglage que le moteur ne prend pas encore en paramètre reste
// en LECTURE SEULE. C'est le cas de la détection de la maison et des délais de la surveillance.

import AdeonaCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Général", systemImage: "gearshape") { pane { GeneralSection() } }
            Tab("Tunnel", systemImage: "lock.shield") { pane { TunnelSettingsSection() } }
            Tab("Profil", systemImage: "doc.text") { pane { ProfileSection() } }
            Tab("Maison", systemImage: "house") { pane { HomeSection() } }
            Tab("Surveillance", systemImage: "waveform.path.ecg") {
                pane {
                    SurveillanceSection()
                    SwitchSection()
                }
            }
            Tab("Barre des menus", systemImage: "menubar.rectangle") { pane { MenuBarSection() } }
            Tab("Avancé", systemImage: "slider.horizontal.3") { pane { DiagnosticSection() } }
        }
        .frame(width: 620)
        .frame(minHeight: 440)
    }

    private func pane<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Form { content() }
            .formStyle(.grouped)
    }
}

/// Valeur non modifiable, avec la raison au survol. Libellé et raison sont traduits par le catalogue.
private struct ReadOnly: View {
    let label: LocalizedStringKey
    let value: String
    var why: LocalizedStringKey = "Réglage fixé dans le moteur pour l'instant."

    var body: some View {
        LabeledContent(label) { Text(value).foregroundStyle(Theme.secondary) }.help(why)
    }
}

private func seconds(_ duration: Duration) -> String {
    let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    // Virgule ou point décimal selon la langue (I7).
    return value.formatted(.number.precision(.fractionLength(0...1))) + " s"
}

// MARK: - Général

private struct GeneralSection: View {
    @Environment(AppModel.self) private var model
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        @Bindable var prefs = model.prefs
        Section {
            Toggle("Ouvrir Adeona à l'ouverture de session", isOn: Binding(get: { loginItem }, set: setLoginItem))
            if let loginError {
                Text(loginError).font(.callout).foregroundStyle(Theme.red)
            }
            Picker("Au lancement, en cas de panne", selection: $prefs.startupMode) {
                Text("Reprendre le dernier choix").tag("last")
                ForEach(PlainText.modes, id: \.self) { Text(PlainText.modeLabel($0)).tag($0.rawValue) }
            }
            Toggle("Prévenir par des notifications", isOn: $prefs.notifications)
                .onChange(of: prefs.notifications) { _, on in if on { model.notifier.requestAuthorization() } }
        } footer: {
            Text("Connexion de secours et retour, relais injoignable, tunnel en panne. Au plus une alerte par sujet toutes les 5 minutes.")
        }
        Section {
            ForEach(PlainText.modes, id: \.self) { mode in
                LabeledContent(PlainText.modeLabel(mode)) {
                    Text(PlainText.modeHelp(mode, order: model.prefs.fallbackOrder))
                        .foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("En cas de panne")
        } footer: {
            Text("Le choix se fait dans le menu de la barre des menus ou dans l'Aperçu.")
        }
        Section {} footer: {
            // Version de l'app et de l'extension : celle en service si le tunnel a
            // répondu, sinon celle embarquée dans l'app ; un écart entre les deux est signalé.
            Text(verbatim: versionLine)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var versionLine: String {
        let info = Bundle.main.infoDictionary
        let app = BundleVersion(version: info?["CFBundleShortVersionString"] as? String, build: info?["CFBundleVersion"] as? String)
        let status = model.tunnel.lastStatus
        let running = BundleVersion(version: status?.extensionVersion, build: status?.extensionBuild)
        return VersionText.line(app: app, running: running, embedded: Self.embeddedExtension)
    }

    /// L'extension embarquée dans l'app (`Contents/Library/SystemExtensions`), lue une fois.
    private static let embeddedExtension: BundleVersion? = {
        let dir = Bundle.main.bundleURL.appending(path: "Contents/Library/SystemExtensions")
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        guard let url = items.first(where: { $0.pathExtension == "systemextension" }),
              let info = Bundle(url: url)?.infoDictionary else { return nil }
        return BundleVersion(version: info["CFBundleShortVersionString"] as? String, build: info["CFBundleVersion"] as? String)
    }()

    private func setLoginItem(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = String(localized: "Ouverture de session : \(error.localizedDescription)")
        }
        loginItem = SMAppService.mainApp.status == .enabled
    }
}

// MARK: - Maison

private struct HomeSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // Réseau, serveur et certificat : `[Home]` du profil de site (profile.conf), en lecture seule
        // ici — une valeur ne vit qu'à un endroit. Délais : HomeDetector (AdeonaCore).
        let home = SiteProfileStore.shared.profile.home
        let detector = HomeDetector(subnet: home?.subnet ?? "")
        let state = model.state
        @Bindable var prefs = model.prefs
        Section {
            LabeledContent("Nom affiché") {
                TextField(String(), text: $prefs.homeName, prompt: Text("Maison"))
                    .accessibilityLabel("Nom affiché de la maison")
            }
            ReadOnly(label: "Réseau local", value: home?.subnet ?? String(localized: "absent du profil : la maison n'est pas reconnue"))
            ReadOnly(label: "Serveur qui prouve qu'on est chez soi", value: home?.broker.text ?? "—")
            ReadOnly(label: "Certificat attendu", value: home?.brokerName ?? "—")
            ReadOnly(label: "Attendre avant de passer en direct", value: "\(Int(detector.stableSeconds)) s")
            ReadOnly(label: "Vérifier à nouveau toutes les", value: "\(Int(detector.recheckSeconds)) s")
            LabeledContent("Actuellement") {
                Text(PlainText.routeSentence(tunnel: state.tunnel, routing: model.routing, splitOn: model.tunnel.splitRoutes))
                    .multilineTextAlignment(.trailing)
            }
        } header: {
            Text("Reconnaître le réseau de la maison")
        } footer: {
            Text("À la maison, les appareils locaux sont joints directement plutôt que par le relais. Une adresse IP ne suffit pas : Adeona vérifie aussi un certificat. Le réseau, le serveur et le certificat viennent de la section [Home] du profil (onglet Profil). Le nom affiché sert dans le schéma du tunnel, le diagnostic et les statistiques ; laissé vide, c'est « Maison ».")
        }
    }
}

// MARK: - Profil

/// L'état du profil de site : le fichier, ses trois sections, ses défauts. Lecture seule : une
/// valeur ne vit qu'à un endroit, le fichier (décision P3 du 14/12).
private struct ProfileSection: View {
    @State private var openFailure: String?

    var body: some View {
        let store = SiteProfileStore.shared
        let profile = store.profile
        Section {
            SmallLine(SiteProfileText.file(exists: store.fileExists, unreadable: store.unreadable, profile: profile,
                                           problems: store.problems.count))
            LabeledContent("Emplacement") {
                Text(SiteProfileStore.fileURL.path(percentEncoded: false))
                    .font(.callout).foregroundStyle(Theme.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
            }
            HStack {
                Spacer()
                Button(store.fileExists ? "Ouvrir le profil" : "Créer le profil") { open() }
                    .help(store.fileExists ? "Ouvre profile.conf dans votre éditeur de texte."
                          : "Crée profile.conf à partir de l'exemple, entièrement commenté, puis l'ouvre.")
                Button("Afficher dans le Finder") {
                    let url = SiteProfileStore.fileURL
                    if store.fileExists { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    else { NSWorkspace.shared.open(url.deletingLastPathComponent()) }
                }
                Button("Recharger") { store.reload() }
                    .help("Adeona relit le fichier toutes les 3 s ; ce bouton le relit tout de suite.")
            }
            if let openFailure { SmallLine(LineText("✕ \(openFailure)", .bad)) }
        } header: {
            Text("Fichier du profil")
        } footer: {
            Text("Le profil décrit votre installation : le réseau de la maison, le hub et les sondes. Il s'édite dans le fichier, au format de WireGuard, et s'applique seul en quelques secondes, tunnel compris. Vos préférences restent dans les autres onglets.")
        }

        Section("Sections") {
            SmallLine(SiteProfileText.home(profile))
            SmallLine(SiteProfileText.hub(profile))
            SmallLine(SiteProfileText.probes(profile))
        }

        if !store.problems.isEmpty {
            Section {
                ForEach(Array(store.problems.enumerated()), id: \.offset) { _, problem in
                    SmallLine(LineText("⚠ \(problem)", .warning))
                }
            } header: {
                Text("Défauts")
            } footer: {
                Text("Une section incomplète est ignorée ; les autres restent en service.")
            }
        }
    }

    private func open() {
        let store = SiteProfileStore.shared
        let url = store.createFromExampleIfMissing()
        store.reload()
        openFailure = nil
        if NSWorkspace.shared.open(url) { return }
        // Aucune app associée aux .conf : TextEdit, présent sur tout Mac.
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                Task { @MainActor in openFailure = String(localized: "Impossible d'ouvrir le profil : \(error.localizedDescription)") }
            }
        }
    }
}

// MARK: - Surveillance

private struct SurveillanceSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var prefs = model.prefs
        let kinds = prefs.fallbackOrder.kinds
        Section {
            ForEach(Array(kinds.enumerated()), id: \.element) { position, kind in
                HStack {
                    Image(systemName: kind.symbol).frame(width: 20).foregroundStyle(Theme.secondary)
                    Text(verbatim: "\(position + 1). \(kind.label)")
                    Spacer()
                    Button { move(kind, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.borderless)
                        .disabled(position == 0)
                        .accessibilityLabel("Monter \(kind.label)")
                    Button { move(kind, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless)
                        .disabled(position == kinds.count - 1)
                        .accessibilityLabel("Descendre \(kind.label)")
                }
            }
        } header: {
            Text("Ordre de secours")
        } footer: {
            Text("En mode Automatique, Adeona essaie les connexions dans cet ordre, puis revient d'elle-même vers la mieux classée qui fonctionne, même d'une connexion au forfait vers une autre : placez en premier celle dont le forfait est le plus large. L'ordre s'applique aussi au menu et à l'icône.")
        }

        let config = MonitorConfig.standard
        Section {
            ReadOnly(label: "Vérifier le tunnel toutes les", value: seconds(config.interval))
            ReadOnly(label: "Déclarer une panne après", value: String(localized: "\(config.failureThreshold) échecs"))
            ReadOnly(label: "Attendre une réponse au plus", value: seconds(config.probeTimeout))
            ReadOnly(label: "En panne, espacer les essais jusqu'à", value: config.degradedBackoff.last.map(seconds) ?? "—")
            TextField("Réseaux des routeurs 4G/5G", text: $prefs.mobileSubnetsText, prompt: Text("aucun"))
                .help("Sous-réseaux IPv4 séparés par des virgules. Une interface filaire qui y a une adresse est classée « Routeur mobile ».")
            if prefs.mobileSubnets.text != prefs.mobileSubnetsText.trimmingCharacters(in: .whitespaces) {
                // Ce que le moteur a compris, quand la saisie n'est pas déjà sous sa forme normale.
                Text(prefs.mobileSubnets.prefixes.isEmpty ? "Aucun réseau reconnu dans cette saisie." : "Compris : \(prefs.mobileSubnets.text)")
                    .font(.callout).foregroundStyle(Theme.secondary)
            }
        } header: {
            Text("Détection des pannes")
        } footer: {
            Text("Un routeur 4G/5G branché sur un dock est vu par macOS comme un Ethernet : déclarer son réseau le range dans « Routeur mobile », pour que le tunnel n'y parte pas seul.")
        }
    }

    private func move(_ kind: InterfaceKind, by offset: Int) {
        var kinds = model.prefs.fallbackOrder.kinds
        guard let from = kinds.firstIndex(of: kind), kinds.indices.contains(from + offset) else { return }
        kinds.swapAt(from, from + offset)
        model.prefs.fallbackOrder = FallbackOrder(kinds: kinds)
    }
}

// MARK: - Changement de connexion

private struct SwitchSection: View {
    var body: some View {
        let config = SwitchConfig.standard
        Section {
            ReadOnly(label: "Revenir sur une connexion meilleure de", value: String(localized: "15 points"), why: "Sans effet avant le score des interfaces (F1).")
            ReadOnly(label: "… pendant au moins", value: "60 s", why: "Sans effet avant le score des interfaces (F1).")
            ReadOnly(label: "Délai pour vérifier un changement", value: seconds(config.verifyBudget))
            ReadOnly(label: "Contrôle avant changement", value: String(localized: "route + \(config.preflightEchoCount) pings"))
        } header: {
            Text("Changement de connexion")
        }
    }
}

// MARK: - Barre des menus

private struct MenuBarSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var prefs = model.prefs
        Section {
            Picker("Style de l'icône", selection: $prefs.iconStyle) {
                ForEach(Preferences.IconStyle.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.radioGroup)
            Picker("Texte à côté de l'icône", selection: $prefs.iconText) {
                ForEach(Preferences.IconText.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Toggle("Colorer l'icône en cas de problème", isOn: $prefs.alertColor)
        } footer: {
            Text("L'icône montre la qualité de chaque connexion dans l'ordre de secours ; celle qui porte le tunnel est mise en avant.")
        }
    }
}

// MARK: - Avancé

private struct DiagnosticSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var confirmUninstall = false

    var body: some View {
        Section {
            LabeledContent("État") {
                HStack {
                    Text(model.sysext.state.displayLabel).foregroundStyle(Theme.secondary)
                    Button("Activer") { Task { await model.activateExtension() } }
                    Button("Désinstaller…") { confirmUninstall = true }
                }
            }
            .confirmationDialog("Désinstaller l'extension système ?", isPresented: $confirmUninstall) {
                Button("Désinstaller", role: .destructive) { Task { await model.sysext.deactivate() } }
            } message: {
                Text("Le tunnel s'arrête et ne pourra plus monter avant une nouvelle activation, que macOS vous demandera d'autoriser.")
            }
        } header: {
            Text("Extension système")
        } footer: {
            Text("Elle fait vivre le tunnel, même quand la fenêtre d'Adeona est fermée.")
        }

        Section("Partage de connexion de l'iPhone par USB") {
            LabeledContent("« Désactiver sauf si nécessaire » doit être décoché") {
                // L'état de l'option n'est pas lu (emplacement non établi sur macOS 27) : rappel seulement.
                Button("Ouvrir Réglages Réseau") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }

        Section("Diagnostic") {
            LabeledContent("Journaux des mesures (CSV)") {
                Button("Afficher dans le Finder") { NSWorkspace.shared.open(SwitchProtocolRunner.outputDirectory) }
            }
            LabeledContent("Banc d'essai de bascule") {
                Button("Ouvrir") { openWindow(id: "bench") }
            }
        }
    }
}
