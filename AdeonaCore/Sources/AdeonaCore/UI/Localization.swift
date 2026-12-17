// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — langue des textes. Cadrage du 14/12, I1-I9.
//
// Le français est la langue source (I2) ; les traductions vivent dans
// Resources/Localizable.xcstrings, mis à jour par scripts/sync-strings.sh. Un texte sans
// traduction reste en français.
//
// Langue (I6) : dans l'app et dans l'extension, celle que macOS choisit pour Adeona
// (Réglages Système › Général › Langue et région › Applications). Ailleurs — tests, outils en
// ligne de commande —, le français : un résultat ne dépend pas de la langue de la machine (I9).
// Un test ponctuel passe une autre langue pour lui seul avec `withLanguage(_:_:)`.
//
// Le journal n'est pas traduit (I4) : il n'appelle jamais `tr`.
//
// ⚠️ `Resources/fr.lproj` doit exister : sans lui, macOS croit que le paquet ne parle qu'anglais
// et un utilisateur qui a mis le français en premier, l'anglais en second, lirait l'anglais.

import Foundation

public enum Localization {
    /// Une langue et ses textes.
    struct Texts: Sendable {
        var language: String
        var bundle: Bundle
    }

    /// Langue fixée pour la tâche en cours (tests ponctuels en anglais) : sans effet ailleurs.
    @TaskLocal static var scoped: Texts?

    /// La langue du processus : celle de macOS dans une app, le français ailleurs.
    static let process: Texts = insideApp
        ? Texts(language: Bundle.module.preferredLocalizations.first ?? "fr", bundle: .module)
        : texts(for: "fr") ?? Texts(language: "fr", bundle: .module)

    static var current: Bundle { (scoped ?? process).bundle }

    /// Code de la langue des textes en vigueur (« fr », « en »).
    public static var language: String { (scoped ?? process).language }

    /// Les textes d'une langue du catalogue, ou nil si elle n'y est pas.
    public static func bundle(for language: String) -> Bundle? {
        Bundle.module.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:))
    }

    static func texts(for language: String) -> Texts? {
        bundle(for: language).map { Texts(language: language, bundle: $0) }
    }

    /// Exécute `body` avec les textes de `language` (« en », « fr ») pour cette tâche seulement.
    public static func withLanguage<T>(_ language: String, _ body: () throws -> T) rethrows -> T {
        try $scoped.withValue(texts(for: language), operation: body)
    }

    /// Format des nombres et des dates des textes (I7) : celui de la langue des textes, pour qu'une
    /// phrase française ne porte pas de point décimal (« 12,5 Mbit/s », « 12.5 Mbit/s »). Les
    /// tests sont ainsi reproductibles sur toute machine.
    public static var locale: Locale { Locale(identifier: language) }

    /// Les langues dans lesquelles le paquet a des textes.
    public static var languages: [String] { Bundle.module.localizations.sorted() }

    private static var insideApp: Bool {
        ["app", "appex", "systemextension"].contains(Bundle.main.bundleURL.pathExtension)
    }
}

/// Un texte de l'interface, dans la langue en vigueur. Toujours un littéral : c'est ce que la
/// compilation relève pour le catalogue.
func tr(_ value: String.LocalizationValue) -> String {
    String(localized: value, bundle: Localization.current, locale: Localization.locale)
}
