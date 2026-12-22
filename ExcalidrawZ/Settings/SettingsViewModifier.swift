//
//  SettingsViewModifier.swift
//  ExcalidrawZ
//
//  Created by Chocoford on 11/29/25.
//

import SwiftUI
import ChocofordUI

struct SettingsSheetPresentationModifier: ViewModifier {
    @ObservedObject private var router = SettingsRouter.shared
    @State private var isSettingsPresented = false

    func body(content: Content) -> some View {
        content
            .watch(value: router.iOSSettingsPresentationRequestID) { requestID in
                guard requestID > 0 else { return }
                isSettingsPresented = true
            }
            .fixedModal(isPresented: $isSettingsPresented, size: SettingsView.iPadModalSize) {
                settingsSheetContent
            }
    }

    @ViewBuilder
    private var settingsSheetContent: some View {
        if #available(iOS 16.4, *) {
            SettingsView()
                .presentationContentInteraction(.scrolls)
                .swiftyAlert()
        } else {
            SettingsView()
                .swiftyAlert()
        }
    }
}
