// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — spike zéro. Activation / désactivation de l'extension système (§6.1, limite 14.10).

import Foundation
import os
import SystemExtensions

@Observable
@MainActor
final class SystemExtensionActivator: NSObject {
    enum State: Equatable {
        case unknown
        case requesting(String)
        case needsUserApproval
        case activated
        case willCompleteAfterReboot
        case deactivated
        case failed(String)

        var label: String {
            switch self {
            case .unknown: return "état inconnu (lancer « Activer »)"
            case .requesting(let what): return "demande en cours : \(what)"
            case .needsUserApproval: return "approbation requise dans Réglages › Général › Ouverture et extensions"
            case .activated: return "activée"
            case .willCompleteAfterReboot: return "activée après redémarrage"
            case .deactivated: return "désactivée"
            case .failed(let why): return "échec : \(why)"
            }
        }

        /// Le même état pour l'interface, traduit (lot 2bis) ; `label` reste celui du journal (I4).
        var displayLabel: String {
            switch self {
            case .unknown: return String(localized: "état inconnu (lancer « Activer »)")
            case .requesting(let what): return String(localized: "demande en cours : \(what)")
            case .needsUserApproval: return String(localized: "approbation requise dans Réglages › Général › Ouverture et extensions")
            case .activated: return String(localized: "activée")
            case .willCompleteAfterReboot: return String(localized: "activée après redémarrage")
            case .deactivated: return String(localized: "désactivée")
            case .failed(let why): return String(localized: "échec : \(why)")
            }
        }
    }

    private(set) var state: State = .unknown
    var journal: Journal?

    private var continuation: CheckedContinuation<Void, Never>?
    private var pendingIsActivation = true
    /// Lu par le délégué (hors acteur principal) : remplacer même à version égale ?
    private let forceReplace = OSAllocatedUnfairLock(initialState: true)
    /// L'activation en cours a été annulée par nous parce que la bonne version est déjà active.
    private let keptCurrent = OSAllocatedUnfairLock(initialState: false)

    /// `force` : le bouton « Activer » remplace toujours (en développement on itère à version égale).
    /// Sans `force` (au lancement de l'app, demande du 16/12) : macOS ne remplace que si la version
    /// diffère ; à version égale l'extension active est gardée et le tunnel n'est pas coupé.
    func activate(force: Bool = true) async {
        forceReplace.withLock { $0 = force }
        keptCurrent.withLock { $0 = false }
        await submit(OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: AdeonaIDs.tunnel, queue: .main),
                     label: force ? "activation" : "vérification au lancement", isActivation: true)
    }

    /// « Désinstaller l'extension » (CDC limite 14.10) : une extension système survit à la suppression de l'app.
    func deactivate() async {
        await submit(OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: AdeonaIDs.tunnel, queue: .main), label: "désactivation", isActivation: false)
    }

    private func submit(_ request: OSSystemExtensionRequest, label: String, isActivation: Bool) async {
        guard continuation == nil else { return }
        pendingIsActivation = isActivation
        state = .requesting(label)
        journal?.log("sysext: \(label) demandée")
        request.delegate = self
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            continuation = cont
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    private func finish(_ newState: State) {
        state = newState
        journal?.log("sysext: \(newState.label)")
        continuation?.resume()
        continuation = nil
    }
}

extension SystemExtensionActivator: OSSystemExtensionRequestDelegate {
    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        if forceReplace.withLock({ $0 }) { return .replace }
        let same = existing.bundleVersion == ext.bundleVersion && existing.bundleShortVersion == ext.bundleShortVersion
        if same { keptCurrent.withLock { $0 = true } }
        return same ? .cancel : .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in
            state = .needsUserApproval
            journal?.log("sysext: approbation utilisateur requise")
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in
            switch result {
            case .completed:
                finish(pendingIsActivation ? .activated : .deactivated)
            case .willCompleteAfterReboot:
                finish(.willCompleteAfterReboot)
            @unknown default:
                finish(.failed("résultat inconnu \(result.rawValue)"))
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        // Notre propre annulation à version égale n'est pas un échec : l'extension active est la bonne.
        let kept = keptCurrent.withLock { $0 } && (error as? OSSystemExtensionError)?.code == .requestCanceled
        Task { @MainActor in
            if kept { journal?.log("sysext: même version déjà active, gardée") }
            finish(kept ? .activated : .failed(error.localizedDescription))
        }
    }
}
