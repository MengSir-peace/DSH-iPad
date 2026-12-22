//
//  FixedModal.swift
//  ExcalidrawZ
//
//  On iPad, a centered card instead of a sheet: it can't be dragged, a tap on the
//  dimmed area outside closes it, and a ✕ sits in its top-right corner. A system sheet
//  always follows the finger a little even with interactive dismiss turned off, so the
//  card is drawn by hand over a transparent full-screen cover. iPhone keeps the sheet.
//

import SwiftUI
import UIKit

extension View {
    /// Presents `content` as a fixed card on iPad and as a normal sheet on iPhone.
    func fixedModal<Card: View>(
        isPresented: Binding<Bool>,
        size: CGSize,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Card
    ) -> some View {
        modifier(FixedModalModifier(isPresented: isPresented, size: size, onDismiss: onDismiss, card: content))
    }

    /// Keeps a tap outside the card from closing it, e.g. while a connection is in flight.
    /// The ✕ still works, like a Cancel button.
    func fixedModalOutsideTapDisabled(_ disabled: Bool) -> some View {
        preference(key: FixedModalOutsideTapDisabledKey.self, value: disabled)
    }
}

extension EnvironmentValues {
    /// Closes the surrounding fixed card with its fade. Nil inside a plain sheet, where
    /// `dismiss` is the way out.
    var fixedModalClose: (() -> Void)? {
        get { self[FixedModalCloseKey.self] }
        set { self[FixedModalCloseKey.self] = newValue }
    }
}

private struct FixedModalCloseKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

private struct FixedModalOutsideTapDisabledKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

private struct FixedModalModifier<Card: View>: ViewModifier {
    @Binding var isPresented: Bool
    let size: CGSize
    let onDismiss: (() -> Void)?
    let card: () -> Card

    /// Mirrors `isPresented`, but always changes without animation so the cover never
    /// slides; the card fades in and out by itself.
    @State private var isCoverShown = false

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            content
                .fullScreenCover(isPresented: $isCoverShown, onDismiss: onDismiss) {
                    FixedModalContainer(size: size, close: { isPresented = false }, content: card)
                        .presentationBackground(.clear)
                }
                .onChange(of: isPresented, initial: true) { _, shown in
                    guard shown != isCoverShown else { return }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { isCoverShown = shown }
                }
                .onChange(of: isCoverShown) { _, shown in
                    if isPresented != shown { isPresented = shown }
                }
        } else {
            content.sheet(isPresented: $isPresented, onDismiss: onDismiss, content: card)
        }
    }
}

private struct FixedModalContainer<Content: View>: View {
    let size: CGSize
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isVisible = false
    @State private var isOutsideTapDisabled = false

    /// Room left around the card, so there is always something to tap outside it.
    private let margin: CGFloat = 24

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.opacity(isVisible ? 0.45 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !isOutsideTapDisabled { requestClose() }
                    }
                    .accessibilityHidden(true)
                if isVisible {
                    card
                        // Shrinks with the keyboard: the reader's size already leaves it out.
                        .frame(
                            width: max(0, min(size.width, proxy.size.width - margin * 2)),
                            height: max(0, min(size.height, proxy.size.height - margin * 2))
                        )
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .background(ElevatedInterfaceLevel())
        .onAppear {
            withAnimation(.snappy(duration: 0.22)) { isVisible = true }
        }
        .onPreferenceChange(FixedModalOutsideTapDisabledKey.self) { isOutsideTapDisabled = $0 }
    }

    private var card: some View {
        content()
            .environment(\.fixedModalClose, requestClose)
            // The cover is transparent, and so are navigation views inside it.
            .background(Color(uiColor: .systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(alignment: .topTrailing) { closeButton }
            .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
            .accessibilityAction(.escape) { requestClose() }
    }

    private var closeButton: some View {
        Button(action: requestClose) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color(uiColor: .tertiarySystemFill)))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel(Text(localizable: .generalButtonClose))
        .padding(.top, 10)
        .padding(.trailing, 10)
    }

    private func requestClose() {
        guard isVisible else { return }
        withAnimation(.easeOut(duration: 0.16)) { isVisible = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { close() }
    }
}

/// Gives the cover the elevated colors a sheet gets (in dark mode, grey cards instead of
/// black), by setting the trait on the hosting controller this lands in.
private struct ElevatedInterfaceLevel: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            parent?.traitOverrides.userInterfaceLevel = .elevated
        }
    }
}
