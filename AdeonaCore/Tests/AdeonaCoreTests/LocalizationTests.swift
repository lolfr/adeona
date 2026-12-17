// SPDX-License-Identifier: AGPL-3.0-or-later
// Langue des textes (cadrage du 14/12, I1-I9) : le français hors d'une app, la langue d'une tâche
// fixée pour elle seule, et un catalogue dont les traductions gardent leurs valeurs insérées.

import Foundation
import Testing
@testable import AdeonaCore

@Test func theCatalogSpeaksFrench() {
    // Sans fr.lproj, macOS croirait le paquet anglais seulement (voir Localization.swift).
    #expect(Localization.languages.contains("fr"))
    // Hors d'une app, les textes sont en français quelle que soit la langue de la machine (I9).
    #expect(Localization.language == "fr")
    #expect(NoticeText.tunnelDown().title == "Tunnel en panne")
}

@Test func anUntranslatedTextStaysFrench() {
    let text = Localization.withLanguage("en") { tr("Texte absent du catalogue, \(3) fois") }
    #expect(text == "Texte absent du catalogue, 3 fois")
    // Une langue que le catalogue n'a pas : le français reste en vigueur.
    #expect(Localization.withLanguage("xx") { Localization.language } == "fr")
}

@Test func numbersFollowTheLanguageOfTheTexts() {
    // I7 : virgule décimale en français, sur toute machine.
    #expect(PlainText.decimal(2.5, digits: 1) == "2,5")
    #expect(PlainText.lossText(2.5) == "2,5 % de pertes")
    #expect(SpeedtestText.rate(3.5) == "3,5 Mbit/s")
}

// MARK: - Catalogue (I9)

/// Le catalogue du paquet, lu dans les sources (ce que le dépôt versionne).
private func catalog() throws -> [String: Any] {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/AdeonaCore/Resources/Localizable.xcstrings")
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    return try #require(object as? [String: Any])
}

/// Les valeurs d'une traduction : une seule, ou une par variante (pluriel, appareil).
private func values(_ unit: Any?) -> [String] {
    guard let unit = unit as? [String: Any] else { return [] }
    var found: [String] = []
    if let string = unit["stringUnit"] as? [String: Any], let value = string["value"] as? String { found.append(value) }
    if let variations = unit["variations"] as? [String: Any] {
        for case let kind as [String: Any] in variations.values {
            for variant in kind.values { found += values(variant) }
        }
    }
    return found
}

/// Les valeurs insérées d'un texte, par type et dans l'ordre des types (l'ordre des mots peut
/// changer d'une langue à l'autre) : « %@ », « %lld », « %1$@ » → « @ », « lld », « @ ».
private func specifiers(_ text: String) -> [String] {
    let pattern = try! NSRegularExpression(pattern: #"%(?:\d+\$)?(@|lld|llu|ld|lu|lf|d|u|f|%)"#)
    let range = NSRange(text.startIndex..., in: text)
    return pattern.matches(in: text, range: range)
        .compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
        .filter { $0 != "%" }
        .sorted()
}

@Test func specifiersAreReadInAnyOrder() {
    #expect(specifiers("%1$@ → %2$@ · %lld ms") == ["@", "@", "lld"])
    #expect(specifiers("100 %% · %@") == ["@"])
}

@Test func everyTranslationKeepsItsInsertedValues() throws {
    let strings = try #require(try catalog()["strings"] as? [String: Any])
    #expect(!strings.isEmpty)
    for (key, entry) in strings {
        let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
        for (language, unit) in localizations {
            for value in values(unit) {
                #expect(specifiers(value) == specifiers(key), "« \(key) » en \(language) : « \(value) »")
            }
        }
    }
}

@Test func everyTextIsTranslatedInEnglish() throws {
    let strings = try #require(try catalog()["strings"] as? [String: Any])
    for (key, entry) in strings {
        let entry = entry as? [String: Any] ?? [:]
        if entry["shouldTranslate"] as? Bool == false { continue }
        let english = (entry["localizations"] as? [String: Any])?["en"]
        #expect(!values(english).isEmpty, "« \(key) » n'a pas de traduction anglaise")
    }
}

/// Quelques textes en anglais (I9) : la traduction est bien lue, valeurs insérées comprises, et le
/// nom de maison par défaut suit la langue (I8).
@Test(.enabled(if: englishIsCompiled, uncompiledCatalog)) func someTextsReadInEnglish() {
    Localization.withLanguage("en") {
        #expect(NoticeText.tunnelDown().title == "Tunnel Down")
        #expect(NoticeText.delay(180) == "in about 3 min")
        #expect(PlainText.defaultHomeName == "Home")
        #expect(Localization.language == "en")
    }
    #expect(NoticeText.tunnelDown().title == "Tunnel en panne")
    #expect(PlainText.defaultHomeName == "Maison")
}

/// Le format des nombres suit la langue des textes (I7).
@Test(.enabled(if: englishIsCompiled, uncompiledCatalog)) func decimalsFollowTheLanguage() {
    #expect(PlainText.decimal(12.5, digits: 1) == "12,5")
    Localization.withLanguage("en") { #expect(PlainText.decimal(12.5, digits: 1) == "12.5") }
}

/// Le `swift test` de Swift 6.3 (Xcode 26) copie le catalogue sans le compiler : l'anglais n'existe
/// pas à l'exécution, ces tests sont alors sautés. xcodebuild le compile toujours ; la CI passe par
/// lui et ne les saute jamais (elle échouerait plutôt).
private let englishIsCompiled = Localization.bundle(for: "en") != nil
    || ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
private let uncompiledCatalog: Comment = "catalogue non compilé par ce swift test : xcodebuild test -scheme AdeonaCore -destination platform=macOS"
