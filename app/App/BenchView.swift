// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — spike zéro. UI utilitaire, sans charte : elle sert à prouver §13, pas à préfigurer §11.

import AdeonaCore
import SwiftUI

/// Banc d'essai du spike zéro (protocole §13.3, boutons « brut », CSV), gardé tel quel comme
/// fenêtre de l'app (consigne d'interface du 30/11, §2).
struct BenchView: View {
    @Environment(AppModel.self) private var model
    @Environment(SystemExtensionActivator.self) private var sysext
    @Environment(TunnelController.self) private var tunnel
    @Environment(InterfaceLister.self) private var interfaces
    @Environment(Journal.self) private var journal
    @Environment(TunnelSurveillance.self) private var surveillance

    @State private var runner = SwitchProtocolRunner()
    @State private var direct = DirectBench()
    @State private var initialPin: NetInterface?
    @State private var statusTimer: Task<Void, Never>?

    var body: some View {
        Form {
            extensionSection
            configurationSection
            tunnelSection
            surveillanceSection
            interfacesSection
            directSection
            protocolSection
            journalSection
        }
        .formStyle(.grouped)
        .onAppear { startStatusPolling() }
        .onDisappear { statusTimer?.cancel() }
        // Tunnel arrêté : la surveillance n'a plus rien à surveiller (elle conclurait à une panne).
        .onChange(of: tunnel.isRunning) { _, running in
            if !running { surveillance.stop(journal: journal) }
        }
    }

    private var surveillanceSection: some View {
        @Bindable var surveillance = surveillance
        return Section {
            HStack {
                Toggle("Surveillance active", isOn: Binding(
                    get: { surveillance.isRunning },
                    set: { on in
                        if on { surveillance.start(tunnel: tunnel, lister: interfaces, journal: journal) }
                        else { surveillance.stop(journal: journal) }
                    }
                ))
                .disabled(!tunnel.isRunning)
                Picker("Mode", selection: $surveillance.mode) {
                    Text("Manuel").tag(MonitorMode.manual)
                    Text("Suivi").tag(MonitorMode.follow)
                    Text("Verrouillé").tag(MonitorMode.locked)
                }
                .frame(maxWidth: 260)
                Spacer()
                if let url = surveillance.logURL {
                    Button("CSV") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
            LabeledContent("État", value: surveillance.healthLabel)
            LabeledContent("Dernier RTT par le tunnel", value: surveillance.lastRttMs.map { String(format: "%.0f ms", $0) } ?? "—")
            if !surveillance.lastEvent.isEmpty {
                LabeledContent("Dernier événement", value: surveillance.lastEvent)
            }
        } header: {
            Text("Surveillance continue (§7.2) · écho par le tunnel toutes les 2 s · panne après 3 échecs")
        } footer: {
            Text("Réaction : relance sur un nouveau port (tous les modes), puis bascule gardée Ethernet → Wi-Fi → iPhone (Suivi seulement), sinon tunnel dégradé.")
                .font(.caption)
        }
    }

    // MARK: - Sections

    private var extensionSection: some View {
        Section("Extension système") {
            LabeledContent("État", value: sysext.state.label)
            HStack {
                Button("Activer") { Task { await model.activateExtension() } }
                Button("Désinstaller l'extension") { Task { await sysext.deactivate() } }
                Spacer()
                Text("Hors /Applications : `systemextensionsctl developer on`")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var configurationSection: some View {
        @Bindable var tunnel = tunnel
        return Section {
            TextEditor(text: $tunnel.wgQuickConfig)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 150)
            HStack {
                Button("Enregistrer la configuration") { Task { await tunnel.save() } }
                    .disabled(tunnel.isRunning)
                Button("Modèle") { tunnel.wgQuickConfig = Self.configTemplate }
                    .disabled(!tunnel.wgQuickConfig.isEmpty)
                Spacer()
            }
        } header: {
            Text("Configuration wg-quick (un seul pair : le VPS · AllowedIPs = adresse tunnel du VPS)")
        } footer: {
            Text("Clés : `wg genkey | tee mac.key | wg pubkey`. La clé privée est stockée dans les préférences VPN du système, comme avec l'app WireGuard. Un AllowedIPs en /0 est refusé par l'extension (D3).")
                .font(.caption)
        }
    }

    private var tunnelSection: some View {
        Section("Tunnel") {
            LabeledContent("État", value: tunnel.status.label)
            if let s = tunnel.lastStatus {
                LabeledContent("Interface utun", value: s.utunName ?? "?")
                LabeledContent("Épinglé sur", value: pinnedLabel(s.boundIfIndex))
                LabeledContent("Endpoint", value: s.endpoint ?? "—")
                LabeledContent("Dernier handshake", value: s.lastHandshakeAge.map { String(format: "il y a %.0f s", $0) } ?? "jamais")
                LabeledContent("Trafic", value: "↓ \(Self.bytes(s.rxBytes)) · ↑ \(Self.bytes(s.txBytes))")
                LabeledContent("Backend", value: "wireguard-go \(s.backendVersion)")
            }
            if let error = tunnel.lastError {
                Text(error).foregroundStyle(.red).font(.callout)
            }
            HStack {
                Picker("Épinglage initial", selection: $initialPin) {
                    Text("aucun (route par défaut)").tag(NetInterface?.none)
                    ForEach(interfaces.interfaces) { iface in
                        Text("\(iface.displayName) · \(iface.name)").tag(NetInterface?.some(iface))
                    }
                }
                .frame(maxWidth: 360)
                Button("Démarrer") { tunnel.start(initialInterfaceIndex: initialPin?.index) }
                    .disabled(tunnel.manager == nil || tunnel.isRunning || tunnel.status == .connecting)
                Button("Arrêter") { tunnel.stop() }
                    .disabled(!tunnel.isRunning && tunnel.status != .connecting)
                Button("Rafraîchir") { Task { await tunnel.refreshStatus() } }
                    .disabled(!tunnel.isRunning)
                Button("Essai : sondes dans l'extension") { Task { await tunnel.probeExtension() } }
                    .help("Essai de faisabilité (surveillance app fermée) : l'extension liste les interfaces et envoie ses propres échos. Lecture seule, résultat au journal.")
                    .disabled(!tunnel.isRunning)
            }
            // §7.4 : mode à trois états. Automatique = maison reconnue (preuve TLS vers le broker de [Home] par
            // l'interface du LAN, puis 5 s stables) → préfixes hors du réseau du hub retirés à chaud.
            HStack {
                Picker("Routes du split", selection: Binding(
                    get: { tunnel.routeMode },
                    set: { mode in Task { await tunnel.setRouteMode(mode) } }
                )) {
                    ForEach(RouteMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 480)
                .disabled(!tunnel.isRunning)
                Spacer()
                if let url = tunnel.splitLogURL {
                    Button("CSV") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
            .help("§7.4 : le tunnel, l'épinglage et la surveillance continuent ; seules les routes hors du hub changent.")
            LabeledContent("Split", value: (tunnel.splitRoutes.map { $0 ? "annoncé (par le hub)" : "retiré (en direct)" } ?? "état inconnu")
                           + (tunnel.splitReason.map { " · \($0)" } ?? ""))
        }
    }

    private var interfacesSection: some View {
        @Bindable var interfaces = interfaces
        return Section {
            ForEach(interfaces.interfaces) { iface in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(iface.displayName).fontWeight(.semibold)
                            Text("\(iface.name) · ifIndex \(iface.index)").foregroundStyle(.secondary)
                            if tunnel.lastStatus?.boundIfIndex == iface.index {
                                Text("épinglé").font(.caption).padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(.tint.opacity(0.2), in: Capsule())
                            }
                        }
                        Text(iface.summary).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Basculer") {
                        Task {
                            let report = await GuardedSwitch.run(to: iface, tunnel: tunnel, journal: journal, surveillance: surveillance)
                            await runner.recordManualPin(iface, result: nil, report: report, tunnel: tunnel)
                        }
                    }
                    .help("Bascule gardée : pré-vol (route + 3 ICMP), épinglage, vérification par le tunnel sous 2 s, retour arrière si besoin (§7.1)")
                    .disabled(!tunnel.isRunning)
                    Button("brut") {
                        Task {
                            let result = await tunnel.pin(iface)
                            await runner.recordManualPin(iface, result: result, tunnel: tunnel)
                            await tunnel.refreshStatus()
                        }
                    }
                    .help("Épinglage direct, sans pré-vol ni vérification (comportement du spike)")
                    .controlSize(.small)
                    .disabled(!tunnel.isRunning)
                }
            }
            HStack {
                Button("Rafraîchir la liste") { interfaces.refresh() }
                Toggle("Tout afficher (lo, utun, awdl…)", isOn: $interfaces.showAll)
                    .onChange(of: interfaces.showAll) { interfaces.refresh() }
                Spacer()
                Button("Désépingler") {
                    Task {
                        let result = await tunnel.pin(nil)
                        await runner.recordManualPin(nil, result: result, tunnel: tunnel)
                        await tunnel.refreshStatus()
                    }
                }
                .disabled(!tunnel.isRunning)
            }
        } header: {
            Text("Interfaces · « Basculer » = bascule gardée (§7.1) · « brut » = épinglage direct du socket UDP")
        }
    }

    /// Spike « ordre des services » (cadrage trafic direct du 01/12, lot 1) : le geste brut, mesuré.
    private var directSection: some View {
        Section {
            ForEach(Array(direct.services.enumerated()), id: \.element.id) { position, service in
                HStack {
                    Text("\(position + 1). \(service.name)").fontWeight(position == 0 ? .semibold : .regular)
                    Text(service.bsdName ?? "sans interface").foregroundStyle(.secondary)
                    if service.bsdName != nil, service.bsdName == interfaces.primaryInterfaceName {
                        Text("principale").font(.caption).padding(.horizontal, 6).padding(.vertical, 1)
                            .background(.tint.opacity(0.2), in: Capsule())
                    }
                    if !service.enabled { Text("désactivé").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button("Basculer (gardé)") {
                        Task { await direct.guarded(service, tunnel: tunnel, lister: interfaces, journal: journal, surveillance: surveillance) }
                    }
                    .help("Bascule gardée du trafic direct : pré-vol par cette interface, ordre des services, vérification sous 20 s, retour arrière")
                    .disabled(direct.busy || position == 0 || service.bsdName == nil)
                    Button("brut") {
                        Task { await direct.moveFirst(service, lister: interfaces, journal: journal) }
                    }
                    .help("Met le service en tête sans pré-vol ni vérification (spike du 30/11)")
                    .controlSize(.small)
                    .disabled(direct.busy || position == 0 || service.bsdName == nil)
                }
            }
            HStack {
                Button("Rafraîchir") { direct.refresh() }
                Toggle("avec le tunnel", isOn: Binding(get: { direct.withTunnel }, set: { direct.withTunnel = $0 }))
                    .help("Basculer aussi le tunnel sur la même interface, d'abord (sans coupure)")
                if let phase = direct.phase {
                    Text("étape : \(String(describing: phase))").foregroundStyle(.secondary)
                }
                Button("Restaurer l'ordre de départ") {
                    Task { await direct.restore(lister: interfaces, journal: journal) }
                }
                .disabled(direct.busy || direct.initialOrder == nil)
                Spacer()
                if let url = direct.logURL {
                    Button("CSV") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
        } header: {
            Text("Trafic direct · ordre des services de macOS · « Basculer (gardé) » = lot 2, « brut » = spike")
        } footer: {
            Text("Les deux gestes déplacent les nouvelles connexions du Mac (les anciennes restent sur l'ancien lien tant qu'il est branché) et changent les résolveurs DNS. macOS demande une autorisation, une fois par session. « Restaurer » remet l'ordre trouvé au premier usage.")
                .font(.caption)
        }
        .onAppear { direct.refresh() }
    }

    private var protocolSection: some View {
        @Bindable var runner = runner
        return Section {
            HStack {
                Picker("A", selection: $runner.interfaceA) {
                    Text("—").tag(NetInterface?.none)
                    ForEach(interfaces.interfaces) { Text("\($0.displayName) · \($0.name)").tag(NetInterface?.some($0)) }
                }
                Picker("B", selection: $runner.interfaceB) {
                    Text("—").tag(NetInterface?.none)
                    ForEach(interfaces.interfaces) { Text("\($0.displayName) · \($0.name)").tag(NetInterface?.some($0)) }
                }
            }
            HStack {
                Stepper("Cycles : \(runner.cycles)", value: $runner.cycles, in: 1...100)
                Stepper("Attente : \(Int(runner.dwellSeconds)) s", value: $runner.dwellSeconds, in: 5...300, step: 5)
                Toggle("Bascule gardée", isOn: $runner.guarded)
                    .disabled(runner.isRunning)
                Spacer()
                Text(runner.progress).foregroundStyle(.secondary)
            }
            HStack {
                Button("Lancer le protocole") { runner.start(tunnel: tunnel, journal: journal, surveillance: surveillance) }
                    .disabled(runner.isRunning || !tunnel.isRunning)
                Button("Interrompre") { runner.cancel() }
                    .disabled(!runner.isRunning)
                Spacer()
                if let url = runner.outputURL {
                    Button("Ouvrir le dossier des CSV") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
        } header: {
            Text("Protocole §13.3 · A → B → A, \(runner.cycles) cycles · lancer scripts/measure.sh avant")
        } footer: {
            Text("Critères : session SSH intacte sur les dix cycles, perte ≤ 2 s par bascule, délai de bascule < 500 ms.")
                .font(.caption)
        }
    }

    private var journalSection: some View {
        Section("Journal") {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(journal.text)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .id("bottom")
                }
                .frame(minHeight: 160, maxHeight: 260)
                .onChange(of: journal.lines.count) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    // MARK: - Helpers

    private func pinnedLabel(_ index: UInt32) -> String {
        guard index != 0 else { return "rien (route par défaut)" }
        if let iface = interfaces.interfaces.first(where: { $0.index == index }) {
            return "\(iface.displayName) · \(iface.name) · ifIndex \(index)"
        }
        return "ifIndex \(index) (interface disparue ?)"
    }

    private func startStatusPolling() {
        statusTimer?.cancel()
        statusTimer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if tunnel.isRunning { await tunnel.refreshStatus() }
            }
        }
    }

    private static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .binary)
    }

    static let configTemplate = """
    [Interface]
    PrivateKey = <clé privée du Mac — wg genkey>
    Address = 10.77.0.2/32
    MTU = 1280

    [Peer]
    # Hub. AllowedIPs réduit au hub lui-même (§13.3).
    PublicKey = <clé publique du VPS>
    Endpoint = vps.example.org:51820
    AllowedIPs = 10.77.0.1/32
    PersistentKeepalive = 25
    """
}
