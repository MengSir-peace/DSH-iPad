//
//  AppPreference.swift
//  ExcalidrawZ
//
//  Created by Dove Zachary on 2024/10/8.
//

import SwiftUI

import ChocofordUI

final class AppPreference: ObservableObject {
    enum Appearance: String, RadioGroupCase {
        case light
        case dark
        case auto

        var text: String {
            switch self {
                case .light:
                    return String(localizable: .settingsAppearanceColorScemeLight)
                case .dark:
                    return String(localizable: .settingsAppearanceColorScemeDark)
                case .auto:
                    return String(localizable: .settingsAppearanceColorScemeAuto)
            }
        }

        var id: String {
            self.text
        }

        var colorScheme: ColorScheme? {
            switch self {
                case .light:
                    return .light
                case .dark:
                    return .dark
                case .auto:
                    return nil
            }
        }
    }
    @AppStorage("appearance") var appearance: Appearance = .auto

    /// The app's own language, kept where iOS keeps the per-app language
    /// (`AppleLanguages` in the app's defaults), so it reads the same as
    /// Settings › DSH-iPad › Language. It applies the next time the app opens.
    enum Language: String, RadioGroupCase {
        case system
        case zhHans = "zh-Hans"
        case en

        var text: String {
            switch self {
                case .system:
                    return String(localizable: .settingsLanguageSystem)
                case .zhHans:
                    return "中文"
                case .en:
                    return "English"
            }
        }

        var id: String { rawValue }

        fileprivate static let defaultsKey = "AppleLanguages"

        fileprivate static var stored: Language {
            guard let domain = Bundle.main.bundleIdentifier,
                  let first = (UserDefaults.standard.persistentDomain(forName: domain)?[defaultsKey] as? [String])?.first
            else { return .system }
            if first.hasPrefix("zh") { return .zhHans }
            if first.hasPrefix("en") { return .en }
            return .system
        }
    }

    @Published private(set) var language: Language = Language.stored {
        didSet {
            guard language != oldValue else { return }
            if language == .system {
                UserDefaults.standard.removeObject(forKey: Language.defaultsKey)
            } else {
                UserDefaults.standard.set([language.rawValue], forKey: Language.defaultsKey)
            }
        }
    }

    /// iOS has no way for an app to reopen itself, so this saves and quits;
    /// the app comes back in `language` when it's opened again.
    @MainActor
    func switchLanguageAndQuit(to language: Language) {
        self.language = language
        UserDefaults.standard.synchronize()
        PersistenceController.shared.save()
        exit(0)
    }
}
