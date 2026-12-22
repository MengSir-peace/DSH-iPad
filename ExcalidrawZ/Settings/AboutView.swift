//
//  AboutView.swift
//  ExcalidrawZ
//
//  Created by Dove Zachary on 2024/9/7.
//

import SwiftUI

struct AboutView: View {
    var body: some View {
        Form {
            content()
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func content() -> some View {
        Section {
            HStack {
                Text(.localizable(.settingsAboutVersion))
                Spacer()
                Text(Bundle.main.infoDictionary!["CFBundleShortVersionString"] as! String)
                    .foregroundColor(.secondary)
            }
            HStack {
                Text(.localizable(.settingsAboutBuild))
                Spacer()
                Text(Bundle.main.infoDictionary!["CFBundleVersion"] as! String)
                    .foregroundColor(.secondary)
            }
        } header: {
            HStack {
                Spacer(minLength: 0)
                VStack(spacing: 0) {
                    Image("AppIcon-macOS")
                        .resizable()
                        .frame(width: 128, height: 128)
                    Text(Bundle.main.infoDictionary!["CFBundleDisplayName"] as! String)
                        .font(.title3)
                        .fontWeight(.bold)
                }
                Spacer(minLength: 0)
            }
            // Grouped forms uppercase headers; the name has its own case.
            .textCase(nil)
            .padding(.bottom)
        } footer: {
            Text(.localizable(.settingsAboutCredits))
        }
    }
}

#Preview {
    AboutView()
}
