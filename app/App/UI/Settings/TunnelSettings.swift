// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — réglages, section « Tunnel WireGuard » (consigne du 30/11, §6.4).
// Le formulaire et l'éditeur de texte écrivent la même configuration wg-quick, sans perte :
// `WgQuickDocument` (AdeonaCore) garde chaque ligne, `TunnelForm` ne réécrit que ce qui change.
// La configuration ne se modifie que tunnel arrêté.

import AdeonaCore
import SwiftUI
import UniformTypeIdentifiers

/// État d'édition de la configuration, entre le chargement et « Enregistrer ».
@Observable
@MainActor
final class TunnelSettingsModel {
    private(set) var document = WgQuickDocument(text: "")
    var form = TunnelForm(document: WgQuickDocument(text: ""), hubNetwork: SiteProfileStore.shared.profile.hub?.network)
    /// Texte tel qu'enregistré : sert à savoir s'il y a des modifications en attente.
    private var savedText = ""
    var message: String?

    /// Texte que donnerait l'enregistrement du formulaire.
    var pendingText: String {
        var copy = document
        form.apply(to: &copy)
        return copy.text
    }

    var isDirty: Bool { pendingText != savedText }
    var problems: [String] { form.problems(hubNetwork: SiteProfileStore.shared.profile.hub?.network) }

    /// Recharge depuis la configuration enregistrée (ouverture, ou enregistrement fait ailleurs).
    func load(saved text: String) {
        savedText = text
        replace(with: text)
    }

    /// Remplace le contenu édité (import d'un fichier, éditeur de texte) sans l'enregistrer.
    func replace(with text: String) {
        document = WgQuickDocument(text: text)
        form = TunnelForm(document: document, hubNetwork: SiteProfileStore.shared.profile.hub?.network)
    }

    func save(to tunnel: TunnelController) async {
        let text = pendingText
        tunnel.wgQuickConfig = text
        await tunnel.save()
        if tunnel.lastError == nil {
            load(saved: text)
            message = String(localized: "Configuration enregistrée.")
        } else {
            message = tunnel.lastError
        }
    }
}

struct TunnelSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var settings = TunnelSettingsModel()
    @State private var newPrefix = ""
    @State private var prefixProblem: String?
    @State private var confirmRegenerate = false
    @State private var importing = false
    @State private var rawText: String?
    @State private var loaded = false

    var body: some View {
        @Bindable var settings = settings
        @Bindable var prefs = model.prefs
        let locked = model.tunnel.isRunning || model.tunnel.status == .connecting

        Section {
            LabeledContent("Nom affiché du relais") {
                TextField(String(), text: $prefs.hubName, prompt: Text(model.hubName))
                    .accessibilityLabel("Nom affiché du relais")
            }

            if locked {
                Label("Coupez le tunnel pour modifier.", systemImage: "lock")
                    .foregroundStyle(Theme.amber)
            }

            Group {
                LabeledContent("Clé privée du Mac") {
                    HStack {
                        // Jamais affichée : seul son état l'est.
                        Text(WgKeys.publicKey(fromPrivate: settings.form.privateKey) != nil ? "définie · jamais affichée" : "absente ou invalide")
                            .foregroundStyle(Theme.secondary)
                        Button("Régénérer…") { confirmRegenerate = true }
                    }
                }
                LabeledContent("Clé publique du Mac") {
                    let derived = WgKeys.publicKey(fromPrivate: settings.form.privateKey)
                    HStack {
                        Text(derived ?? "—").textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        Button("Copier") { copy(derived ?? "") }.disabled(derived == nil)
                    }
                }
                field("Clé publique du relais", $settings.form.hubPublicKey)
                field("Adresse du relais", $settings.form.endpoint, prompt: String(localized: "hôte:port"))
                field("Adresse du tunnel", $settings.form.address, prompt: "10.0.0.2/32")
                field("Keepalive (s)", $settings.form.keepalive, prompt: "25")
                field("MTU", $settings.form.mtu, prompt: "1280")
                prefixes
            }
            .disabled(locked)

            ForEach(settings.problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.red)
            }

            HStack {
                Button("Enregistrer") { Task { await settings.save(to: model.tunnel) } }
                    .keyboardShortcut("s")
                    .disabled(locked || !settings.isDirty || !settings.problems.isEmpty)
                Button("Annuler les modifications") { settings.load(saved: model.tunnel.wgQuickConfig) }
                    .disabled(!settings.isDirty)
                Spacer()
                Button("Importer un fichier…") { importing = true }.disabled(locked)
                Button("Modifier en texte…") { rawText = settings.pendingText }.disabled(locked)
            }
            .onAppear {
                // Une seule fois : une ligne qui réapparaît ne doit pas jeter une saisie en cours.
                if !loaded { settings.load(saved: model.tunnel.wgQuickConfig); loaded = true }
            }
            // Enregistrée ailleurs (banc d'essai) : on suit, sauf si une saisie est en cours ici.
            .onChange(of: model.tunnel.wgQuickConfig) { _, saved in
                if !settings.isDirty { settings.load(saved: saved) }
            }
            .confirmationDialog("Régénérer la clé privée du Mac ?", isPresented: $confirmRegenerate) {
                Button("Régénérer", role: .destructive) { settings.form.privateKey = WgKeys.generatePrivateKey() }
            } message: {
                Text("Le hub ne connaît que la clé publique actuelle : après enregistrement, le tunnel ne montera plus tant que la nouvelle clé publique n'aura pas été déclarée sur le relais.")
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .data]) { result in
                importFile(result)
            }
            .sheet(isPresented: Binding(get: { rawText != nil }, set: { if !$0 { rawText = nil } })) {
                RawEditor(text: Binding(get: { rawText ?? "" }, set: { rawText = $0 })) { accepted in
                    if let accepted { settings.replace(with: accepted) }
                    rawText = nil
                }
            }
            if let message = settings.message {
                Text(message).font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
            }
        } header: {
            Text("Relais WireGuard")
        } footer: {
            Text("La clé privée reste dans les préférences VPN du système. macOS efface cette configuration si l'app est supprimée : « Importer un fichier… » la remet d'un clic.")
                .font(Theme.font(Theme.small))
        }
    }

    // MARK: - Préfixes du split

    @ViewBuilder private var prefixes: some View {
        @Bindable var settings = settings
        LabeledContent("Réseaux joints par le tunnel") {
            VStack(alignment: .trailing, spacing: 4) {
                if settings.form.splitPrefixes.isEmpty {
                    Text("aucun : le tunnel ne joint que le relais").foregroundStyle(Theme.secondary)
                }
                ForEach(settings.form.splitPrefixes, id: \.self) { prefix in
                    HStack {
                        Text(prefix)
                        Button("Retirer") { settings.form.splitPrefixes.removeAll { $0 == prefix } }
                            .accessibilityLabel("Retirer \(prefix)")
                    }
                }
                HStack {
                    TextField(String(), text: $newPrefix, prompt: Text(verbatim: "192.0.2.10/32"))
                        .frame(width: 200)
                        .onSubmit(addPrefix)
                        .accessibilityLabel("Nouveau réseau")
                    Button("Ajouter", action: addPrefix).disabled(newPrefix.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let prefixProblem {
                    Text(prefixProblem).font(Theme.font(Theme.small)).foregroundStyle(Theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func addPrefix() {
        let text = newPrefix.trimmingCharacters(in: .whitespaces)
        prefixProblem = TunnelForm.splitPrefixProblem(text, hubNetwork: SiteProfileStore.shared.profile.hub?.network, existing: settings.form.splitPrefixes)
        guard prefixProblem == nil, let prefix = IPPrefix(text) else { return }
        settings.form.splitPrefixes.append(prefix.text)
        newPrefix = ""
    }

    // MARK: - Briques

    /// Libellé traduit par le catalogue ; l'exemple (`prompt`) est montré tel quel.
    private func field(_ label: LocalizedStringKey, _ value: Binding<String>, prompt: String = "") -> some View {
        LabeledContent(label) {
            TextField(String(), text: value, prompt: Text(verbatim: prompt)).accessibilityLabel(label)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func importFile(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            settings.message = String(localized: "Import impossible : \(error.localizedDescription)")
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                settings.message = String(localized: "Import impossible : fichier illisible.")
                return
            }
            settings.replace(with: text)
            settings.message = String(localized: "Fichier importé : vérifie, puis « Enregistrer ».")
        }
    }
}

/// Éditeur brut, le même texte que le formulaire.
private struct RawEditor: View {
    @Binding var text: String
    let done: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Configuration wg-quick").font(Theme.font(Theme.value, weight: .semibold))
            Text("Ce texte contient la clé privée. « Appliquer » le reporte dans le formulaire ; rien n'est enregistré avant « Enregistrer ».")
                .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .frame(minWidth: 640, minHeight: 360)
            HStack {
                Spacer()
                Button("Annuler") { done(nil) }.keyboardShortcut(.cancelAction)
                Button("Appliquer") { done(text) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
    }
}
