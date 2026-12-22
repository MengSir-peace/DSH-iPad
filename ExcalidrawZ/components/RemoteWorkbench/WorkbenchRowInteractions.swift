//
//  WorkbenchRowInteractions.swift
//  ExcalidrawZ
//
//  文件树一行的点按、长按和拖动,都装在同一个 UIView 上。长按到时间行会浮起,右侧同时弹出
//  操作面板(手指还按着):这时一动就收起面板、转成拖动;不动松手面板留着再点。面板不是
//  presented controller、只是盖在窗口上的一层,不会打断正在进行的触摸;按住时的触摸也
//  落不到面板的按钮上,拖动时不会误触。触控板右键弹同一个面板。
//

import SwiftUI
import UIKit

/// One item of a tree row's menu. `perform` gets the row's view, to anchor a popover on.
struct WorkbenchRowAction {
    let title: String
    let systemImage: String
    var isDestructive = false
    /// Opens something of its own (share sheet, delete confirmation, name prompt, file
    /// picker): the row stays lit until that closes, not just the menu.
    var opensFollowUp = false
    let perform: (UIView) -> Void

    /// The share sheet for `url`, as a popover from the row; `onClose` once it's gone.
    static func share(_ url: URL, title: String, onClose: @escaping () -> Void) -> WorkbenchRowAction {
        WorkbenchRowAction(title: title, systemImage: "square.and.arrow.up", opensFollowUp: true) { view in
            presentShare(url, from: view, onClose: onClose)
        }
    }

    /// The share sheet for `url`, as a popover from `view`. A view no longer on screen (a
    /// row scrolled away while its file was fetched) points it at the middle of the window.
    static func presentShare(_ url: URL, from view: UIView?, onClose: @escaping () -> Void) {
        let anchor = view?.window != nil ? view : nil
        guard let window = anchor?.window ?? keyWindow, let presenter = presenter(in: window) else { return onClose() }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            if let anchor {
                popover.sourceView = anchor
                popover.sourceRect = anchor.bounds
            } else {
                popover.sourceView = window
                popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
        }
        activity.completionWithItemsHandler = { _, _, _, _ in onClose() }
        presenter.present(activity, animated: true)
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
    }

    /// The controller on top of `view`'s window, to present from.
    static func presenter(for view: UIView) -> UIViewController? {
        view.window.flatMap(presenter(in:))
    }

    private static func presenter(in window: UIWindow) -> UIViewController? {
        guard var presenter = window.rootViewController else { return nil }
        while let presented = presenter.presentedViewController { presenter = presented }
        return presenter
    }
}

/// Lets SwiftUI content anchor a UIKit popover (the share sheet): the view behind it.
struct WorkbenchViewAnchor: UIViewRepresentable {
    final class Box {
        weak var view: UIView?
    }

    let box: Box

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        box.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        box.view = view
    }
}

/// A remote file being fetched to share or Quick Look: how far along, and a way to stop.
struct WorkbenchPreparingView: View {
    let preparing: WorkbenchPreparing

    @EnvironmentObject private var workbench: RemoteWorkbenchState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(localizable: .workbenchPreparing(preparing.name))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WB.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Button(String(localizable: .workbenchCancel)) {
                    workbench.cancelPreparing()
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WB.accentText)
                .frame(minHeight: 32)
            }
            if let fraction = preparing.fraction {
                WorkbenchProgressBar(fraction: fraction)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
    }
}

/// Shows `content` and takes the row's taps, its long-press / right-click menu and its drag.
struct WorkbenchRowInteractions<Content: View>: UIViewRepresentable {
    let content: Content
    let accessibilityLabel: String
    let isSelected: Bool
    /// Menu sections, with separators between them.
    let menu: [[WorkbenchRowAction]]
    /// `nil`: the row can't be dragged.
    let dragItem: (() -> UIDragItem)?
    let onDragEnd: () -> Void
    /// The menu is opening (long press or right click).
    let onMenu: () -> Void
    /// The menu has closed; `true` when the chosen action opened something of its own.
    let onMenuClose: (_ followUp: Bool) -> Void
    let onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(host: UIHostingController(rootView: content))
    }

    func makeUIView(context: Context) -> RowView {
        let coordinator = context.coordinator
        let view = RowView()
        view.backgroundColor = .clear
        let host = coordinator.host
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        // The row view takes every touch; the hosted content only draws.
        host.view.isUserInteractionEnabled = false
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)

        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tapped))
        tap.delegate = coordinator
        view.addGestureRecognizer(tap)
        coordinator.tap = tap
        let press = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.pressed(_:)))
        press.delegate = coordinator
        view.addGestureRecognizer(press)
        let rightClick = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.rightClicked))
        rightClick.buttonMaskRequired = .secondary
        // The button mask means nothing to a finger: without this a plain tap is a "right click".
        rightClick.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        view.addGestureRecognizer(rightClick)
        let fingerUp = WorkbenchTouchEndTracker { [weak coordinator] in coordinator?.fingerLifted() }
        fingerUp.delegate = coordinator
        view.addGestureRecognizer(fingerUp)
        let drag = UIDragInteraction(delegate: coordinator)
        view.addInteraction(drag)
        coordinator.drag = drag

        view.isAccessibilityElement = true
        view.onActivate = { [weak coordinator] in coordinator?.onTap() }
        return view
    }

    func updateUIView(_ view: RowView, context: Context) {
        let coordinator = context.coordinator
        coordinator.host.rootView = content
        coordinator.menu = menu
        coordinator.dragItem = dragItem
        coordinator.onDragEnd = onDragEnd
        coordinator.onMenu = onMenu
        coordinator.onMenuClose = onMenuClose
        coordinator.onTap = onTap
        coordinator.drag?.isEnabled = dragItem != nil
        view.accessibilityLabel = accessibilityLabel
        view.accessibilityTraits = isSelected ? [.button, .selected] : .button
        // VoiceOver reaches the same actions through the rotor.
        view.accessibilityCustomActions = menu.joined().map { item in
            UIAccessibilityCustomAction(name: item.title) { [weak view] _ in
                guard let view else { return false }
                item.perform(view)
                return true
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: RowView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let fitting = context.coordinator.host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: fitting.height)
    }

    final class RowView: UIView {
        var onActivate: () -> Void = {}

        override func accessibilityActivate() -> Bool {
            onActivate()
            return true
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate, UIDragInteractionDelegate {
        /// How long a press is held before the menu opens: the system's long press.
        static var menuDelay: TimeInterval { 0.5 }

        let host: UIHostingController<Content>
        var menu: [[WorkbenchRowAction]] = []
        var dragItem: (() -> UIDragItem)?
        var onDragEnd: () -> Void = {}
        var onMenu: () -> Void = {}
        var onMenuClose: (Bool) -> Void = { _ in }
        var onTap: () -> Void = {}
        weak var drag: UIDragInteraction?
        weak var tap: UITapGestureRecognizer?
        /// The lifted row has started moving: a drag, not a menu.
        private var didMove = false
        /// Where and when the press began: a real move vs the session merely starting, and
        /// a long press vs a tap.
        private var pressPoint = CGPoint.zero
        private var pressStart: TimeInterval = 0
        /// The menu, due once the press has been held for `menuDelay`.
        private var pendingMenu: DispatchWorkItem?

        init(host: UIHostingController<Content>) {
            self.host = host
        }

        @objc func tapped() {
            cancelMenu()
            onTap()
        }

        // A row that can't be dragged (a remote host's) gets its menu from the long press.
        // A draggable row's lift holds the long press back; it times the menu itself (below).
        @objc func pressed(_ press: UILongPressGestureRecognizer) {
            guard press.state == .began, drag?.isEnabled != true, let view = press.view else { return }
            showMenu(from: view)
        }

        // Let go before the menu was due (the drag reports that late): no menu.
        func fingerLifted() {
            cancelMenu()
        }

        @objc func rightClicked(_ click: UITapGestureRecognizer) {
            if let view = click.view { showMenu(from: view) }
        }

        // Every press starts here (the tap sees it first), whatever it turns into.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === tap {
                cancelMenu()
                pressStart = touch.timestamp
            }
            return true
        }

        // The tree's "tap empty space to clear the selection" waits for a row's tap, so a
        // tapped row stays selected. Scrolling doesn't wait.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy other: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === tap,
                  let view = gestureRecognizer.view, let otherView = other.view, otherView !== view else { return false }
            return !(other is UIPanGestureRecognizer) && view.isDescendant(of: otherView)
        }

        // The long press and the finger-up watcher run alongside the drag's lift.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer is UILongPressGestureRecognizer || gestureRecognizer is WorkbenchTouchEndTracker
        }

        private func showMenu(from view: UIView) {
            cancelMenu()
            guard !menu.isEmpty, !WorkbenchRowMenuPanel.isShown(for: view) else { return }
            onMenu()
            WorkbenchRowMenuPanel.show(menu.flatMap { $0 }, from: view) { [weak self] chosen in
                self?.onMenuClose(chosen?.opensFollowUp == true)
            }
        }

        private func cancelMenu() {
            pendingMenu?.cancel()
            pendingMenu = nil
        }

        // MARK: Drag

        func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: UIDragSession) -> [UIDragItem] {
            didMove = false
            if let view = interaction.view { pressPoint = session.location(in: view) }
            return dragItem.map { [$0()] } ?? []
        }

        func dragInteraction(
            _ interaction: UIDragInteraction,
            previewForLifting item: UIDragItem,
            session: UIDragSession
        ) -> UITargetedDragPreview? {
            guard let view = interaction.view, view.window != nil else { return nil }
            let parameters = UIDragPreviewParameters()
            parameters.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: 8)
            parameters.backgroundColor = UIColor(WB.sidebar)
            return UITargetedDragPreview(view: view, parameters: parameters)
        }

        // The lift starts before a long press is due (about 0.35s in): the menu opens once the
        // press has been held `menuDelay`, unless the finger lets go or moves first.
        func dragInteraction(_ interaction: UIDragInteraction, willAnimateLiftWith animator: UIDragAnimating, session: UIDragSession) {
            guard !didMove, let view = interaction.view else { return }
            let menu = DispatchWorkItem { [weak self, weak view] in
                guard let self, let view, !self.didMove else { return }
                self.showMenu(from: view)
            }
            cancelMenu()
            pendingMenu = menu
            let held = ProcessInfo.processInfo.systemUptime - pressStart
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, Self.menuDelay - held), execute: menu)
        }

        // Moving turns it into a drag: the menu goes, and stops covering the drop targets.
        // (This is also called as the session starts, before the finger has gone anywhere.)
        func dragInteraction(_ interaction: UIDragInteraction, sessionDidMove session: UIDragSession) {
            guard !didMove, let view = interaction.view else { return }
            let point = session.location(in: view)
            guard hypot(point.x - pressPoint.x, point.y - pressPoint.y) > 10 else { return }
            didMove = true
            cancelMenu()
            WorkbenchRowMenuPanel.dismissShown()
        }

        // The finger is up: a menu not yet due never comes.
        func dragInteraction(_ interaction: UIDragInteraction, session: UIDragSession, willEndWith operation: UIDropOperation) {
            cancelMenu()
        }

        func dragInteraction(_ interaction: UIDragInteraction, session: UIDragSession, didEndWith operation: UIDropOperation) {
            cancelMenu()
            onDragEnd()
            didMove = false
        }
    }
}

/// Never recognizes anything, so it blocks nothing; it only says when the finger lifts.
private final class WorkbenchTouchEndTracker: UIGestureRecognizer {
    private let onEnd: () -> Void

    init(onEnd: @escaping () -> Void) {
        self.onEnd = onEnd
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        onEnd()
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        onEnd()
        state = .failed
    }
}

/// A row's actions, floating just right of the row over the editor. Laid over the window
/// rather than presented, so it can come up while the finger is still down without
/// disturbing that touch: moving it then drags the row, and the panel goes away.
final class WorkbenchRowMenuPanel: UIView {
    private static weak var shown: WorkbenchRowMenuPanel?

    private weak var anchor: UIView?
    private let card = UIView()
    private var host: UIHostingController<WorkbenchRowMenu>?
    private var shownBounds = CGRect.zero
    /// Called once, as the panel goes, with the action that closed it (if any).
    private var onClose: ((WorkbenchRowAction?) -> Void)?

    static func isShown(for anchor: UIView) -> Bool {
        shown?.anchor === anchor
    }

    static func show(_ items: [WorkbenchRowAction], from anchor: UIView, onClose: @escaping (WorkbenchRowAction?) -> Void) {
        dismissShown(animated: false)
        guard !items.isEmpty, let window = anchor.window else { return onClose(nil) }
        let panel = WorkbenchRowMenuPanel(items: items, anchor: anchor)
        panel.onClose = onClose
        panel.frame = window.bounds
        panel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(panel)
        shown = panel
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        panel.card.alpha = 0
        panel.card.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            panel.card.alpha = 1
            panel.card.transform = .identity
        }
        UIAccessibility.post(notification: .screenChanged, argument: panel.card)
    }

    static func dismissShown(animated: Bool = true) {
        shown?.dismiss(animated: animated)
    }

    private init(items: [WorkbenchRowAction], anchor: UIView) {
        self.anchor = anchor
        super.init(frame: .zero)
        accessibilityViewIsModal = true

        card.backgroundColor = .tertiarySystemBackground
        card.layer.cornerRadius = 13
        card.layer.cornerCurve = .continuous
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.28
        card.layer.shadowRadius = 22
        card.layer.shadowOffset = CGSize(width: 0, height: 8)
        addSubview(card)

        let host = UIHostingController(rootView: WorkbenchRowMenu(items: items) { [weak self] item in
            let anchor = self?.anchor
            self?.dismiss(animated: true, chosen: item)
            if let anchor { item.perform(anchor) }
        })
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        host.view.layer.cornerRadius = 13
        host.view.layer.cornerCurve = .continuous
        host.view.clipsToBounds = true
        card.addSubview(host.view)
        self.host = host
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Next to the row, centered on it, kept inside the window.
    override func layoutSubviews() {
        super.layoutSubviews()
        guard shownBounds == .zero || shownBounds == bounds else {
            // Rotated or resized (split view): the row isn't where the panel points anymore.
            dismiss(animated: false)
            return
        }
        shownBounds = bounds
        guard let anchor, anchor.window === window, let host else { return }
        let size = host.sizeThatFits(in: CGSize(width: 250, height: CGFloat.greatestFiniteMagnitude))
        let row = anchor.convert(anchor.bounds, to: self)
        let area = bounds.inset(by: safeAreaInsets).insetBy(dx: 8, dy: 8)
        let x = min(row.maxX + 8, area.maxX - size.width)
        let y = min(max(row.midY - size.height / 2, area.minY), area.maxY - size.height)
        card.bounds = CGRect(origin: .zero, size: size)
        card.center = CGPoint(x: x + size.width / 2, y: y + size.height / 2)
        card.layer.shadowPath = UIBezierPath(roundedRect: card.bounds, cornerRadius: 13).cgPath
        host.view.frame = card.bounds
    }

    // Anywhere outside the card closes it (that touch does nothing else), like a menu.
    // Touches on the card's buttons also bubble up here: those close it with their action.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, !card.frame.contains(touch.location(in: self)) else { return }
        dismiss(animated: true)
    }

    override func accessibilityPerformEscape() -> Bool {
        dismiss(animated: true)
        return true
    }

    private func dismiss(animated: Bool, chosen: WorkbenchRowAction? = nil) {
        // Out of the way of touches and drops at once; the fade is only for the eye.
        isUserInteractionEnabled = false
        if Self.shown === self { Self.shown = nil }
        let onClose = onClose
        self.onClose = nil
        onClose?(chosen)
        guard animated else { return removeFromSuperview() }
        UIView.animate(withDuration: 0.15) {
            self.card.alpha = 0
        } completion: { _ in
            self.removeFromSuperview()
        }
    }
}

/// The list in a row's menu panel, laid out like a system menu.
struct WorkbenchRowMenu: View {
    let items: [WorkbenchRowAction]
    let choose: (WorkbenchRowAction) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { index in
                if index > 0 { Divider() }
                let item = items[index]
                Button {
                    choose(item)
                } label: {
                    HStack {
                        Text(item.title)
                        Spacer(minLength: 12)
                        Image(systemName: item.systemImage)
                            .frame(width: 22)
                    }
                    .font(.system(size: 17))
                    .foregroundStyle(item.isDestructive ? Color.red : Color.primary)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchRowMenuButtonStyle())
            }
        }
        .frame(width: 250)
    }
}

private struct WorkbenchRowMenuButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.primary.opacity(0.12) : Color.clear)
    }
}
