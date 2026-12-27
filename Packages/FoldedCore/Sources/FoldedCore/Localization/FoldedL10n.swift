import Foundation

/// Supported macOS application languages (resolved strictly from macOS system preferences).
public enum FoldedLanguage: String, CaseIterable, Sendable, Equatable {
    case en = "en"
    case ru = "ru"
    case uk = "uk"
    case de = "de"
    case fr = "fr"
    case es = "es"
    case zhHans = "zh-Hans"
    case ja = "ja"
}

public typealias L10n = FoldedL10n

public enum FoldedL10n {
    /// Resolves the best supported language from macOS `Locale.preferredLanguages`,
    /// supporting exact matches, regional variants, nearest language families,
    /// and falling back to English (`en`).
    public static func resolveLanguage(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> FoldedLanguage {
        for raw in preferredLanguages {
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "_", with: "-")
            guard !tag.isEmpty else { continue }

            // Exact & regional matches
            if tag == "en" || tag.hasPrefix("en-") { return .en }
            if tag == "ru" || tag.hasPrefix("ru-") { return .ru }
            if tag == "uk" || tag.hasPrefix("uk-") { return .uk }
            if tag == "de" || tag.hasPrefix("de-") { return .de }
            if tag == "fr" || tag.hasPrefix("fr-") { return .fr }
            if tag == "es" || tag.hasPrefix("es-") { return .es }
            if tag == "ja" || tag.hasPrefix("ja-") { return .ja }
            if tag == "zh" || tag.hasPrefix("zh-") { return .zhHans }

            // Nearest-language family fallbacks
            if tag == "be" || tag.hasPrefix("be-")
                || tag == "kk" || tag.hasPrefix("kk-")
                || tag == "ky" || tag.hasPrefix("ky-")
                || tag == "tg" || tag.hasPrefix("tg-")
                || tag == "uz-cyrl" || tag.hasPrefix("uz-cyrl-")
            {
                return .ru
            }
            if tag == "gsw" || tag.hasPrefix("gsw-")
                || tag == "lb" || tag.hasPrefix("lb-")
            {
                return .de
            }
            if tag == "ca" || tag.hasPrefix("ca-")
                || tag == "gl" || tag.hasPrefix("gl-")
            {
                return .es
            }
        }
        return .en
    }

    /// Active language automatically selected from macOS system language settings.
    public static let activeLanguage: FoldedLanguage = resolveLanguage()

    private static let activeBundle: Bundle = bundle(for: activeLanguage)
    private static let englishBundle: Bundle = bundle(for: .en)

    public static func bundle(for language: FoldedLanguage) -> Bundle {
        if let path = Bundle.module.path(forResource: language.rawValue, ofType: "lproj"),
           let b = Bundle(path: path)
        {
            return b
        }
        // Fallback for case-insensitive or lowercase lproj directory names on some toolchains
        if let path = Bundle.module.path(forResource: language.rawValue.lowercased(), ofType: "lproj"),
           let b = Bundle(path: path)
        {
            return b
        }
        return Bundle.module
    }

    /// Look up a localized string by key for the active system language (with English fallback).
    public static func tr(_ key: String, language: FoldedLanguage? = nil) -> String {
        let targetBundle = language.map { bundle(for: $0) } ?? activeBundle
        let sentinel = "\u{0000}__FOLDED_MISSING__"
        let val = targetBundle.localizedString(forKey: key, value: sentinel, table: "Localizable")
        if val != sentinel {
            return val
        }
        let fallback = englishBundle.localizedString(forKey: key, value: sentinel, table: "Localizable")
        return fallback != sentinel ? fallback : key
    }

    /// Format a localized string with printf-style arguments (`%@`, `%lld`, `%d`, etc.).
    public static func tr(_ key: String, _ args: CVarArg..., language: FoldedLanguage? = nil) -> String {
        let template = tr(key, language: language)
        return String(format: template, locale: Locale.current, arguments: args)
    }

    /// Localized file count with proper plural rules across Slavic, Western, and CJK languages.
    public static func filesCount(_ count: Int, language: FoldedLanguage? = nil) -> String {
        let lang = language ?? activeLanguage
        switch lang {
        case .ru, .uk:
            let absCount = abs(count)
            let mod100 = absCount % 100
            let mod10 = absCount % 10
            if mod100 >= 11 && mod100 <= 14 {
                return tr("plural.files.many", Int64(count), language: lang)
            }
            switch mod10 {
            case 1: return tr("plural.files.one", Int64(count), language: lang)
            case 2, 3, 4: return tr("plural.files.few", Int64(count), language: lang)
            default: return tr("plural.files.many", Int64(count), language: lang)
            }
        case .en, .de, .fr, .es:
            return count == 1
                ? tr("plural.files.one", Int64(count), language: lang)
                : tr("plural.files.many", Int64(count), language: lang)
        case .zhHans, .ja:
            return tr("plural.files.many", Int64(count), language: lang)
        }
    }

    /// Localized version count (e.g. "3 ver.", "3 верс.", "3 个版本").
    public static func versionsCount(_ count: Int, language: FoldedLanguage? = nil) -> String {
        let lang = language ?? activeLanguage
        return count == 1
            ? tr("plural.versions.one", Int64(count), language: lang)
            : tr("plural.versions.many", Int64(count), language: lang)
    }
}

