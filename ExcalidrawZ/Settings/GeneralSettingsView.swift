//
//  GeneralSettingsView.swift
//  ExcalidrawZ
//
//  Created by Dove Zachary on 2023/5/12.
//

import SwiftUI
import ChocofordUI

struct GeneralSettingsView: View {
    @Environment(\.containerHorizontalSizeClass) private var containerHorizontalSizeClass
    @EnvironmentObject var appPreference: AppPreference
    /// The language picked but not yet confirmed; the picker keeps showing the current one.
    @State private var pendingLanguage: AppPreference.Language?

    private var usesCompactLayout: Bool {
        containerHorizontalSizeClass == .compact
    }

    var body: some View {
        SettingsFormContainer {
            content()
        }
    }

    @ViewBuilder
    private func content() -> some View {
        Section {
            optionSettingCell(.localizable(.settingsAppAppearanceName), selection: $appPreference.appearance, text: \.text)
        } header: {
            if #available(macOS 14.0, *) {
                Text(.localizable(.settingsAppAppearanceName))
            } else {
                Text(.localizable(.settingsAppAppearanceName))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        Section {
            optionSettingCell(.localizable(.settingsLanguageName), selection: languageSelection, text: \.text)
                .alert(
                    String(localizable: .settingsLanguageSwitchTitle),
                    isPresented: Binding(
                        get: { pendingLanguage != nil },
                        set: { if !$0 { pendingLanguage = nil } }
                    ),
                    presenting: pendingLanguage
                ) { language in
                    Button(String(localizable: .settingsLanguageSwitchQuit)) {
                        appPreference.switchLanguageAndQuit(to: language)
                    }
                    Button(String(localizable: .workbenchCancel), role: .cancel) {}
                } message: { _ in
                    Text(localizable: .settingsLanguageSwitchMessage)
                }
        } header: {
            if #available(macOS 14.0, *) {
                Text(.localizable(.settingsLanguageName))
            } else {
                Text(.localizable(.settingsLanguageName))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

#if DEBUG || TEMP_DIAGNOSTICS
        TemporaryDiagnosticsSettingsSection()
#endif
    }

    /// A new pick asks first, since it only takes effect after the app quits.
    private var languageSelection: Binding<AppPreference.Language> {
        Binding(
            get: { appPreference.language },
            set: { if $0 != appPreference.language { pendingLanguage = $0 } }
        )
    }

    @ViewBuilder
    private func optionSettingCell<Option: RadioGroupCase & Hashable>(
        _ title: LocalizedStringKey,
        selection: Binding<Option>,
        text: @escaping (Option) -> String
    ) -> some View {
        if usesCompactLayout {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .fontWeight(.medium)
                optionPicker(selection: selection, text: text)
            }
            .padding(.vertical, 2)
        } else {
            settingCellView(title) {
                HStack(spacing: 16) {
                    RadioGroup(selected: selection) { option, isOn in
                        RadioButton(isOn: isOn) {
                            Text(text(option))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func optionPicker<Option: RadioGroupCase & Hashable>(
        selection: Binding<Option>,
        text: @escaping (Option) -> String
    ) -> some View {
        Picker("", selection: selection) {
            ForEach(Option.allCases) { option in
                Text(text(option)).tag(option)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    func settingCellView<T: View, V: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder trailing: @escaping () -> T,
        @ViewBuilder content: (() -> V) = { EmptyView() }
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .fontWeight(.medium)
                Spacer()
                trailing()
            }
            
            content()
        }
    }
}


#if DEBUG
#Preview {
    GeneralSettingsView()
        .environmentObject(AppPreference())
}


#Preview {
    if #available(macOS 13.0, *) {
        Form {
            
        }
        .formStyle(.grouped)
        .environmentObject(AppPreference())
    }
}
#endif
