// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — le profil de site, lu par l'app (cadrage de publication du 14/12, T4, lot 1b).
//
// Les valeurs propres à une installation (réseau de la maison, hub, sondes) vivent dans UN fichier,
// `~/Library/Application Support/Adeona/profile.conf`, hors du dépôt. L'app est sa seule lectrice :
// elle le relit quand il change, dit ce qui ne va pas ligne par ligne, et le remet à l'extension
// (bac à sable : elle ne peut pas le lire) par la configuration du tunnel.
//
// Sans fichier, le profil est vide et l'app fonctionne quand même : connexions, bascules et débits
// Internet. Chaque section absente éteint seulement ce qui en dépend.

import Foundation
import AdeonaCore

@Observable
@MainActor
final class SiteProfileStore {
    static let shared = SiteProfileStore()

    static var fileURL: URL {
        AppFolders.support.appending(path: SiteProfileFile.fileName)
    }

    private(set) var profile: SiteProfile = .empty
    private(set) var problems: [SiteProfileProblem] = []
    /// Le fichier existe-t-il ? (Absent n'est pas une erreur : profil vide.)
    private(set) var fileExists = false
    /// Le fichier existe mais ne se lit pas (droits, encodage).
    private(set) var unreadable: String?

    /// Rappelé quand le profil LU change (pas à chaque enregistrement du fichier).
    @ObservationIgnored var onChange: ((SiteProfile) -> Void)?
    @ObservationIgnored private var journal: Journal?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var stamp: (Date, Int)?

    /// Première lecture, puis contrôle toutes les 3 s. Un éditeur remplace souvent le fichier au lieu
    /// de l'écrire en place : on compare la date et la taille, pas un descripteur ouvert.
    func start(journal: Journal) {
        self.journal = journal
        reload(force: true)
        watch?.cancel()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                self?.reload(force: false)
            }
        }
    }

    /// Relit le fichier. `force` : même s'il n'a pas changé (bouton « Recharger »).
    func reload(force: Bool = true) {
        let url = Self.fileURL
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let current = attributes.map { (($0[.modificationDate] as? Date) ?? .distantPast, ($0[.size] as? Int) ?? 0) }
        if !force, current?.0 == stamp?.0, current?.1 == stamp?.1 { return }
        stamp = current

        let previous = profile
        guard current != nil else {
            fileExists = false
            unreadable = nil
            problems = []
            profile = .empty
            journal?.log("profil : aucun fichier (\(url.path)) · ni maison, ni hub, ni sondes")
            if previous != profile { onChange?(profile) }
            return
        }
        fileExists = true
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            // Affiché dans Réglages › Profil, traduit ; le journal reste en français (I4).
            unreadable = String(localized: "illisible (droits ou encodage, UTF-8 attendu)")
            journal?.log("profil : \(url.lastPathComponent) illisible (droits ou encodage, UTF-8 attendu) · profil précédent gardé")
            return
        }
        unreadable = nil
        let result = SiteProfileFile.parse(text)
        problems = result.problems
        profile = result.profile
        journal?.log("profil : \(url.lastPathComponent) lu · " + Self.summary(profile)
                     + (problems.isEmpty ? "" : " · \(problems.count) défaut\(problems.count > 1 ? "s" : "")"))
        // Le journal reste en français (I4) : les défauts y sont relus dans cette langue.
        for problem in Localization.withLanguage("fr", { SiteProfileFile.parse(text).problems }) { journal?.log("profil : \(problem)") }
        if previous != profile { onChange?(profile) }
    }

    /// « maison 192.168.0.0/24 · hub 10.8.0.0/24 · sondes 192.168.0.10:8884 » ; « vide ».
    static func summary(_ profile: SiteProfile) -> String {
        var parts: [String] = []
        if let home = profile.home { parts.append("maison \(home.subnet)") }
        if let hub = profile.hub { parts.append("hub \(hub.network)") }
        if let probes = profile.probes { parts.append("sondes \(probes.broker.text)") }
        return parts.isEmpty ? "vide" : parts.joined(separator: " · ")
    }

    /// Crée le fichier à partir de l'exemple publié s'il n'existe pas, pour l'ouvrir dans un éditeur.
    /// Tout y est COMMENTÉ : les adresses de l'exemple sont des adresses de documentation, qui ne
    /// doivent rien allumer tant qu'on ne les a pas remplacées et décommentées.
    @discardableResult
    func createFromExampleIfMissing() -> URL {
        let url = Self.fileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            let commented = SiteProfileFile.example.split(separator: "\n", omittingEmptySubsequences: false)
                .map { line in line.isEmpty || line.hasPrefix("#") ? String(line) : "# " + line }
                .joined(separator: "\n")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? commented.write(to: url, atomically: true, encoding: .utf8)
            journal?.log("profil : \(url.lastPathComponent) créé à partir de l'exemple, à remplir")
        }
        return url
    }
}
