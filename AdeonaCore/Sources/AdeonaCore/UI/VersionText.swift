// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — la ligne de version en bas de l'onglet Général : la version de l'app
// et celle de l'extension système, chacune avec son numéro de build. Pour l'extension, celle EN
// SERVICE (que macOS fait tourner, donnée par sa réponse `status`) prime ; à défaut, celle EMBARQUÉE
// dans l'app. Si les deux diffèrent, la ligne le dit : c'est le cas où l'on doute d'être sur la
// bonne version (extension pas encore remplacée après une mise à jour).

import Foundation

/// Version courte (`CFBundleShortVersionString`) et build (`CFBundleVersion`) d'un paquet.
public struct BundleVersion: Sendable, Equatable {
    /// Absente d'une extension antérieure à la version 27, qui ne renvoie que son build.
    public let version: String?
    public let build: String

    public init?(version: String?, build: String?) {
        guard let build, !build.isEmpty else { return nil }
        self.version = version.flatMap { $0.isEmpty ? nil : $0 }
        self.build = build
    }

    /// « 0.1.0 (27) », ou « (24) » quand la version courte manque.
    public var text: String { version.map { "\($0) (\(build))" } ?? "(\(build))" }

    /// Même paquet : même build, et même version courte quand les deux la donnent.
    func sameAs(_ other: BundleVersion) -> Bool {
        guard build == other.build else { return false }
        guard let version, let otherVersion = other.version else { return true }
        return version == otherVersion
    }
}

public enum VersionText {
    /// « Adeona 0.1.0 (27) · Extension 0.1.0 (27) », ou la mention « embarquée » / « en service »
    /// quand l'extension en service manque ou diffère de celle de l'app.
    public static func line(app: BundleVersion?, running: BundleVersion?, embedded: BundleVersion?) -> String {
        var parts: [String] = []
        if let app { parts.append("Adeona \(app.text)") }
        if let ext = extensionPart(running: running, embedded: embedded) { parts.append(ext) }
        return parts.joined(separator: " · ")
    }

    static func extensionPart(running: BundleVersion?, embedded: BundleVersion?) -> String? {
        switch (running, embedded) {
        case (nil, nil):
            return nil
        case let (running?, nil):
            return "Extension \(running.text)"
        case let (nil, embedded?):
            return tr("Extension \(embedded.text) embarquée")
        case let (running?, embedded?):
            if running.sameAs(embedded) { return "Extension \((running.version == nil ? embedded : running).text)" }
            // Même version courte : le build suffit pour l'embarquée.
            let other = running.version != nil && running.version == embedded.version ? "(\(embedded.build))" : embedded.text
            return tr("Extension \(running.text) en service, \(other) embarquée")
        }
    }
}
