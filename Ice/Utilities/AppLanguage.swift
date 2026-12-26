//
//  AppLanguage.swift
//  Ice
//

import Foundation
import SwiftUI

/// Supported display languages for the Ice interface.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system = "system"
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    var id: String { rawValue }

    /// Display label in the language picker.
    var displayName: LocalizedStringKey {
        switch self {
        case .system: "System Default"
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        }
    }

    /// Resolves the effective BCP-47 language code (`"en"` or `"zh-Hans"`),
    /// reading the global macOS domain when set to `.system` so app-level
    /// `AppleLanguages` overrides never lock out system detection.
    var resolvedLanguageCode: String {
        switch self {
        case .english:
            return "en"
        case .simplifiedChinese:
            return "zh-Hans"
        case .system:
            let globalLanguages = Defaults.globalDomain["AppleLanguages"] as? [String]
            let firstPreferred = globalLanguages?.first ?? Locale.preferredLanguages.first ?? "en"
            if firstPreferred.lowercased().hasPrefix("zh") {
                return "zh-Hans"
            }
            return "en"
        }
    }

    /// The SwiftUI `Locale` corresponding to the resolved language.
    var locale: Locale {
        Locale(identifier: resolvedLanguageCode)
    }

    /// Applies or clears the app-domain `AppleLanguages` preference so system
    /// dialogs and formatters align with the selected language.
    func applyToUserDefaults() {
        switch self {
        case .system:
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        case .english, .simplifiedChinese:
            UserDefaults.standard.set([resolvedLanguageCode], forKey: "AppleLanguages")
        }
    }

    /// Looks up a localized string immediately from the matching `.lproj` bundle
    /// for AppKit menus, alerts, and dynamic formatted labels.
    func localized(_ key: String) -> String {
        let code = resolvedLanguageCode
        if
            let path = Bundle.main.path(forResource: code, ofType: "lproj"),
            let bundle = Bundle(path: path)
        {
            return bundle.localizedString(forKey: key, value: key, table: nil)
        }
        return Bundle.main.localizedString(forKey: key, value: key, table: nil)
    }

    /// Formats a duration in seconds according to the resolved language.
    func formattedSeconds(_ interval: TimeInterval) -> String {
        let formatted = interval.formatted()
        if resolvedLanguageCode == "zh-Hans" {
            return "\(formatted) 秒"
        }
        if interval == 1 {
            return "\(formatted) second"
        }
        return "\(formatted) seconds"
    }
}
