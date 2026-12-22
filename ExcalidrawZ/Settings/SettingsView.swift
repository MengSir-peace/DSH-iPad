//
//  SettingsView.swift
//  ExcalidrawZ
//
//  Created by Dove Zachary on 2023/5/12.
//

import SwiftUI
import ChocofordUI
import SFSafeSymbols

struct SettingsView: View {
    @Environment(\.containerHorizontalSizeClass) private var containerHorizontalSizeClass
    @Environment(\.containerVerticalSizeClass) private var containerVerticalSizeClass
    @Environment(\.dismiss) private var dismiss
    /// Set when shown as the iPad fixed card, which has its own ✕ in the top-right corner.
    @Environment(\.fixedModalClose) private var fixedModalClose

    /// App-level deep-link bus — see `SettingsRouter` for the rationale on
    /// why this isn't `LayoutState`.
    @ObservedObject private var router = SettingsRouter.shared

    @State private var selection: Route?
    /// Both columns from the start: in the iPad card the split view would otherwise
    /// open on the detail alone, with the list behind the sidebar button.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        content()
            .task {
                // Honor a pending deep-link first; fall back to default tab.
                if let route = router.pendingRoute {
                    selection = route
                    router.pendingRoute = nil
                } else if selection == nil, containerHorizontalSizeClass != .compact {
                    selection = .general
                }
            }
            // The Settings window is reused across openings on macOS, so a
            // second deep-link request after the window already exists won't
            // re-fire `.task` — observe the published value to handle that.
            .watch(value: router.pendingRoute) { newValue in
                guard let newValue else { return }
                selection = newValue
                router.pendingRoute = nil
            }
    }

    /// Same size the iPad page sheet had.
    static let iPadModalSize = CGSize(width: 820, height: 640)

    private func close() {
        if let fixedModalClose { fixedModalClose() } else { dismiss() }
    }


    @ViewBuilder
    private func content() -> some View {
        if #available(macOS 14.0, iOS 17.0, *) {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                sidebar
                    .navigationTitle(.localizable(.settingsNavigationTitle))
            } detail: {
                detail(for: selection)
            }
            // Side by side, as in the old page sheet, rather than the list floating over the page.
            .navigationSplitViewStyle(.balanced)
            
        } else if #available(macOS 13.0, *) {
            NavigationSplitView {
                sidebar
                    .navigationTitle(.localizable(.settingsNavigationTitle))
            } detail: {
                detail(for: selection)
            }
        } else {
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 200)
                detail(for: selection)
            }
            .onAppear {
                if selection == nil {
                    selection = .general
                }
            }
        }
    }
    
    @ViewBuilder
    private var sidebar: some View {
        List(selection: $selection) {
            Section {
                ForEach(Route.allCases) { route in
                    NavigationLink(value: route) {
                        Label(route.text, systemSymbol: route.iconSymbol)
                    }
                }
            }
//            ForEach(Route.allCases) { route in
//                Button {
//                    selection = route
//                } label: {
//                    Text(route.text)
//                }
//                .buttonStyle(
//                    ListButtonStyle(
//                        showIndicator: true,
//                        selected: selection == route
//                    )
//                )
//            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if containerVerticalSizeClass == .compact, fixedModalClose == nil {
                    Button(role: .cancel) {
                        dismiss()
                    } label: {
                        Label(.localizable(.generalButtonClose), systemSymbol: .xmark)
                    }
                }
            }
        }
    }
    
    @ViewBuilder
    private func detail(for selection: Route?) -> some View {
        if let route = selection {
            detailView(for: route)
        } else {
            ZStack {
                Color.clear
                Text("No selection")
            }
        }
    }
    
    @ViewBuilder
    func detailView(for route: Route) -> some View {
        switch route {
            case .general:
                GeneralSettingsView()
            case .model:
                ModelSettingsView()
            case .about:
                AboutView()
        }
    }
}

extension SettingsView {
    enum Route: CaseIterable, Identifiable, Hashable {
        case general
        case model
        case about

        var text: LocalizedStringKey {
            switch self {
                case .general:
                    return .localizable(.settingsGeneralName)
                case .model:
                    return .localizable(.settingsModelName)
                case .about:
                    return .localizable(.settingsAboutName)
            }
        }

        var iconSymbol: SFSymbol {
            switch self {
                case .general:
                    return .gearshape
                case .model:
                    return .cpu
                case .about:
                    return .infoCircle
            }
        }

        var id: String {
            switch self {
                case .general: "general"
                case .model: "model"
                case .about: "about"
            }
        }
    }
}

#if DEBUG
//struct SettingsView_Previews: PreviewProvider {
//    static var previews: some View {
//        SettingsView()
//            .environmentObject(AppSettingsStore())
//            .environmentObject(UpdateChecker())
//    }
//}
#endif
