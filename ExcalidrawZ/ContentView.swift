//
//  ContentView.swift
//  ExcalidrawZ
//
//  Created by Dove Zachary on 2022/12/25.
//

import SwiftUI

import ChocofordUI
import ChocofordEssentials
import SwiftyAlert

struct ContentView: View {
    // Every window is the remote workbench: iPad, iPhone and the Mac (Catalyst).
    // Narrow windows (iPhone, Split View, Slide Over) get the workbench's compact layout.
    var body: some View {
        RemoteWorkbenchView()
            .navigationTitle("")
            .modifier(SettingsSheetPresentationModifier())
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .swiftyAlert(logs: true)
            .containerSizeClassInjection()
            .withContainerSize()
    }
}
