//
//  WorkbenchTheme.swift
//  ExcalidrawZ
//
//  工作台的颜色、尺寸和几个基础控件,取自交互原型(docs/remote-workbench-prototype.html)。
//  工作台里的视图都用这里的值,不用系统默认的分组列表样式。
//

import SwiftUI
import UIKit

enum WB {
    // MARK: Colors (light values from the prototype; dark values keep the same contrast steps)

    /// The top of the sidebar, the tab strip and the agent share one 44pt band; the sidebar's
    /// segmented control and the file toolbar share a 52pt band under it. Their lines meet.
    static let headerBandHeight: CGFloat = 44
    static let toolbarBandHeight: CGFloat = 52

    static let text = dynamic(0x1C1C1E, 0xF2F2F7)
    static let text2 = dynamic(0x45454C, 0xC7C7CC)
    static let text3 = dynamic(0x5F5F66, 0xA1A1A8)
    static let icon = dynamic(0x6E6E75, 0x98989F)
    static let body = dynamic(0x2C2C30, 0xE5E5EA)

    static let surface = dynamic(0xFFFFFF, 0x1C1C1E)
    static let sidebar = dynamic(0xF4F4F6, 0x161618)
    static let sunken = dynamic(0xF9F9FB, 0x232326)
    static let panel = dynamic(0xFBFBFC, 0x19191B)
    static let dockedAgent = dynamic(0xFAFAFB, 0x1A1A1C)
    static let chip = dynamic(0xF0F0F3, 0x2C2C2E)
    static let codeBlock = dynamic(0xF4F4F6, 0x2A2A2D)

    static let border = dynamic(0xE3E3E8, 0x38383C)
    static let hairline = dynamic(0xECECF0, 0x2E2E32)
    static let fieldBorder = dynamic(0xD8D8DE, 0x48484C)
    static let dashed = dynamic(0xC7C7CF, 0x5A5A60)
    static let track = dynamic(0xE4E4E9, 0x2C2C2F)
    static let trackSoft = dynamic(0xECECF0, 0x2A2A2D)

    static let accent = dynamic(0x6965DB, 0x8C89F0)
    /// Accent mixed 88% toward white (the prototype's `mix(accent, 0.88)`).
    static let accentSoft = dynamic(0xEDECFA, 0x2E2D52)
    /// Accent darkened 25%, for text on `accentSoft`.
    static let accentText = dynamic(0x4F4CA4, 0xB4B2FF)

    /// Remote handoff (a conversation running on another machine): blue, apart from the accent and Auto's amber.
    static let remote = dynamic(0x1F6FB2, 0x6FB3F0)
    static let remoteSoft = dynamic(0xE6F1FB, 0x14304A)
    static let remoteLine = dynamic(0xA9CDEE, 0x2A5C86)
    static let remoteText = dynamic(0x175A91, 0x9CCBF5)
    static let folder = dynamic(0x4A78C9, 0x7BA4EC)
    static let success = dynamic(0x1F7A3D, 0x4CC57A)
    static let online = dynamic(0x2F9E44, 0x40C463)
    static let warning = dynamic(0xC26A00, 0xF0A030)
    /// "Agent Auto": a pale amber fill, its border, and text dark enough to read on the fill.
    static let warningSoft = dynamic(0xFFF4E5, 0x3A2A12)
    static let warningLine = dynamic(0xF2C48A, 0x6B4A1E)
    static let warningText = dynamic(0x8A4B00, 0xF5B860)
    static let danger = dynamic(0xB42318, 0xFF6B5E)
    static let offline = dynamic(0xA1A1A8, 0x6E6E75)

    static let iconCode = dynamic(0x5B3CC4, 0xA48BFF)
    static let iconImage = dynamic(0x1F7A3D, 0x4CC57A)
    static let iconPDF = dynamic(0xC4320A, 0xFF7B54)
    static let iconArchive = dynamic(0x8A5A00, 0xE0A740)
    static let archiveTile = dynamic(0xFBF3E4, 0x3A2E16)

    // MARK: Metrics

    static let sidebarWidth: CGFloat = 284
    static let touch: CGFloat = 44
    static let mono = "Menlo"

    static func monoFont(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(rgb: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

private extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}

// MARK: - Segmented control

/// The prototype's segmented control: a grey track with a white, lightly shadowed thumb.
struct WBSegmented<Value: Hashable>: View {
    struct Item {
        var value: Value
        var title: String
    }

    let items: [Item]
    @Binding var selection: Value
    var height: CGFloat = 40
    var fontSize: CGFloat = 14
    var track: Color = WB.track
    var radius: CGFloat = 10

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.value) { item in
                let on = item.value == selection
                Button {
                    selection = item.value
                } label: {
                    Text(item.title)
                        .font(.system(size: fontSize, weight: .semibold))
                        .foregroundStyle(WB.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: height)
                        .background(
                            RoundedRectangle(cornerRadius: radius - 2)
                                .fill(on ? WB.surface : Color.clear)
                                .shadow(color: .black.opacity(on ? 0.12 : 0), radius: 1, y: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: radius).fill(track))
    }
}

// MARK: - Small pieces

/// Small rounded label: neutral ("DSH-iPad", model name) or accent ("当前", "新").
struct WBBadge: View {
    enum Style { case neutral, accent, plain }

    let text: String
    var style: Style = .neutral

    var body: some View {
        Text(text)
            .font(.system(size: style == .accent ? 11 : 12, weight: style == .accent ? .bold : .regular))
            .foregroundStyle(style == .accent ? WB.accentText : WB.text2)
            .lineLimit(1)
            .padding(.horizontal, style == .accent ? 6 : 8)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(style == .accent ? WB.accentSoft : (style == .plain ? WB.chip : WB.track))
            )
    }
}

/// Rounded square holding an icon (host cards, the agent hero).
struct WBIconTile: View {
    let systemName: String
    var size: CGFloat = 36
    var radius: CGFloat = 9
    var iconSize: CGFloat = 18
    var foreground: Color = WB.accentText
    var background: Color = WB.accentSoft

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: iconSize, weight: .medium))
            .foregroundStyle(foreground)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: radius).fill(background))
    }
}

struct WBStatusDot: View {
    let color: Color
    var size: CGFloat = 7

    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
    }
}

/// White card with the prototype's 1pt border.
struct WBCardBackground: ViewModifier {
    var radius: CGFloat = 12
    var fill: Color = WB.surface
    var stroke: Color = WB.border
    var lineWidth: CGFloat = 1

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(stroke, lineWidth: lineWidth))
    }
}

extension View {
    func wbCard(radius: CGFloat = 12, fill: Color = WB.surface, stroke: Color = WB.border, lineWidth: CGFloat = 1) -> some View {
        modifier(WBCardBackground(radius: radius, fill: fill, stroke: stroke, lineWidth: lineWidth))
    }
}

/// Bordered white button used across the workbench ("发给 Agent", "拒绝", "打开").
struct WBOutlineButtonStyle: ButtonStyle {
    var height: CGFloat = 44
    var fontSize: CGFloat = 14

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: fontSize))
            .foregroundStyle(WB.text)
            .padding(.horizontal, 12)
            .frame(minHeight: height)
            .wbCard(radius: 10)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// Filled accent button ("允许一次", "下载到 iPad", "信任并连接").
struct WBPrimaryButtonStyle: ButtonStyle {
    var height: CGFloat = 44
    var fontSize: CGFloat = 15
    var radius: CGFloat = 10
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(minHeight: height)
            .background(RoundedRectangle(cornerRadius: radius).fill(isEnabled ? WB.accent : WB.offline))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Dashed "添加主机" row.
struct WBDashedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(WB.text)
            .frame(maxWidth: .infinity, minHeight: 48)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(WB.dashed, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            )
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: - Menus

/// Content of the prototype's popover menus: a small caption, then rows.
struct WBMenuPanel<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WB.text3)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            content()
        }
        .padding(8)
        .frame(width: 304, alignment: .leading)
        .background(WB.surface)
    }
}

/// One choice in a menu panel; the selected one gets a tinted background and a check.
struct WBMenuRow<Content: View>: View {
    let isSelected: Bool
    var selectedFill: Color = WB.accentSoft
    var checkColor: Color = WB.accentText
    let action: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                content()
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(checkColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(isSelected ? selectedFill : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// "管理主机…" under a hairline at the bottom of a menu panel.
struct WBMenuFooterButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14))
                .foregroundStyle(WB.text)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) { Rectangle().fill(WB.hairline).frame(height: 1) }
        .padding(.top, 4)
    }
}

/// Section caption like "试试", "最近打开", "Agent 权限".
struct WBCaption: View {
    let text: String
    var size: CGFloat = 13

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(WB.text3)
    }
}
