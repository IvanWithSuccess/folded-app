import Foundation
import Testing
@testable import FoldedCore

@Suite("Localization & System Language Resolution Tests")
struct LocalizationTests {

    @Test("System language resolution: exact, regional, nearest family, multi-preference, and English fallback")
    func languageResolutionMatrix() {
        // Exact matches
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["en"]) == .en)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["ru"]) == .ru)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["uk"]) == .uk)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["de"]) == .de)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["fr"]) == .fr)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["es"]) == .es)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["zh-Hans"]) == .zhHans)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["ja"]) == .ja)

        // Regional variants
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["en-GB"]) == .en)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["ru-UA"]) == .ru)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["uk-UA"]) == .uk)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["de-AT"]) == .de)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["fr-CA"]) == .fr)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["es-MX"]) == .es)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["zh-Hant-TW"]) == .zhHans)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["ja-JP"]) == .ja)

        // Nearest-language family fallbacks
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["be-BY"]) == .ru)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["kk-KZ"]) == .ru)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["ky-KG"]) == .ru)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["gsw-CH"]) == .de)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["ca-ES"]) == .es)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["gl-ES"]) == .es)

        // Multi-language macOS preference fallback order
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["pl-PL", "uk-UA", "en-US"]) == .uk)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["ko-KR", "ja-JP"]) == .ja)

        // Unsupported languages fall back cleanly to English
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["ko-KR"]) == .en)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: ["pt-BR"]) == .en)
        #expect(FoldedL10n.resolveLanguage(preferredLanguages: []) == .en)
    }

    @Test("All 8 .lproj bundles load and contain non-empty translations with 100% key parity")
    func allBundlesKeyParity() throws {
        let enBundle = FoldedL10n.bundle(for: .en)
        let enURL = try #require(enBundle.url(forResource: "Localizable", withExtension: "strings"))
        let enDict = try #require(NSDictionary(contentsOf: enURL) as? [String: String])
        #expect(enDict.count >= 400)

        for lang in FoldedLanguage.allCases {
            let b = FoldedL10n.bundle(for: lang)
            let url = try #require(b.url(forResource: "Localizable", withExtension: "strings"))
            let dict = try #require(NSDictionary(contentsOf: url) as? [String: String])
            let missing = Set(enDict.keys).subtracting(dict.keys)
            #expect(missing.isEmpty, "Missing keys in \(lang.rawValue): \(missing.sorted())")
            for (k, v) in dict {
                #expect(!v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty value for \(k) in \(lang.rawValue)")
            }
        }

        // Spot check real runtime lookup across languages
        #expect(L10n.tr("tab.general", language: .en) == "General")
        #expect(L10n.tr("tab.general", language: .ru) == "Основные")
        #expect(L10n.tr("tab.general", language: .uk) == "Загальні")
        #expect(L10n.tr("tab.general", language: .de) == "Allgemein")
        #expect(L10n.tr("tab.general", language: .fr) == "Général")
        #expect(L10n.tr("tab.general", language: .es) == "General")
        #expect(L10n.tr("tab.general", language: .zhHans) == "通用")
        #expect(L10n.tr("tab.general", language: .ja) == "一般")
    }

    @Test("Pluralized file count formatting across Slavic, Western, and CJK languages")
    func pluralFileCounts() {
        #expect(L10n.filesCount(1, language: .en) == "1 file")
        #expect(L10n.filesCount(5, language: .en) == "5 files")

        #expect(L10n.filesCount(1, language: .ru) == "1 файл")
        #expect(L10n.filesCount(2, language: .ru) == "2 файла")
        #expect(L10n.filesCount(5, language: .ru) == "5 файлов")
        #expect(L10n.filesCount(11, language: .ru) == "11 файлов")
        #expect(L10n.filesCount(21, language: .ru) == "21 файл")

        #expect(L10n.filesCount(1, language: .uk) == "1 файл")
        #expect(L10n.filesCount(3, language: .uk) == "3 файли")
        #expect(L10n.filesCount(12, language: .uk) == "12 файлів")

        #expect(L10n.filesCount(1, language: .de) == "1 Datei")
        #expect(L10n.filesCount(4, language: .de) == "4 Dateien")

        #expect(L10n.filesCount(7, language: .zhHans) == "7 个文件")
        #expect(L10n.filesCount(7, language: .ja) == "7 件のファイル")
    }
}

