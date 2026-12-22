//
//  WorkbenchTerminal.swift
//  ExcalidrawZ
//
//  底部面板的「终端」:原生 SwiftTerm 终端,接在远程主机的 SSH 登录 shell 上
//  (和 Agent、文件树用同一条 SSH 连接)。每台主机可以开多个会话,切换面板或标签
//  时会话不断开。
//

#if os(iOS)
import SwiftUI
import UIKit
import SwiftTerm
import Citadel
import NIOCore

@MainActor
final class WorkbenchTerminalSession: NSObject, ObservableObject, Identifiable {
    enum State: Equatable {
        case connecting
        case running
        case ended(String?)
    }

    let id = UUID()
    let hostID: UUID
    let number: Int
    @Published private(set) var state: State = .connecting
    let view: TerminalView

    private var writer: TTYStdinWriter?
    private var task: Task<Void, Never>?

    init(hostID: UUID, number: Int) {
        self.hostID = hostID
        self.number = number
        self.view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 220))
        super.init()
        Self.style(view)
        view.terminalDelegate = self
        start()
    }

    private static func style(_ view: TerminalView) {
        view.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.nativeBackgroundColor = UIColor(red: 0x17 / 255, green: 0x17 / 255, blue: 0x1C / 255, alpha: 1)
        view.nativeForegroundColor = UIColor(red: 0xE6 / 255, green: 0xE6 / 255, blue: 0xEA / 255, alpha: 1)
        view.caretColor = UIColor(red: 0xE6 / 255, green: 0xE6 / 255, blue: 0xEA / 255, alpha: 1)
        view.backgroundColor = view.nativeBackgroundColor
    }

    func start() {
        task?.cancel()
        state = .connecting
        let hostID = hostID
        let terminal = view.getTerminal()
        let columns = terminal.cols
        let rows = terminal.rows
        task = Task { [weak self] in
            do {
                let session = try await RemoteConnectionManager.shared.connectedSession(for: hostID)
                try await session.withShell(columns: columns, rows: rows) { inbound, outbound in
                    await MainActor.run {
                        self?.writer = outbound
                        self?.state = .running
                        self?.syncSize()
                    }
                    for try await chunk in inbound {
                        let bytes: [UInt8]
                        switch chunk {
                            case .stdout(let buffer), .stderr(let buffer):
                                bytes = Array(buffer.readableBytesView)
                        }
                        await MainActor.run {
                            self?.view.feed(byteArray: bytes[...])
                        }
                    }
                }
                self?.finish(nil)
            } catch is CancellationError {
                self?.finish(nil)
            } catch {
                self?.finish(RemoteSSHSession.describe(error))
            }
        }
    }

    private func finish(_ message: String?) {
        writer = nil
        state = .ended(message)
        let note = "\r\n[\(message ?? String(localizable: .workbenchTerminalEnded))]\r\n"
        view.feed(text: note)
    }

    func close() {
        task?.cancel()
        task = nil
        writer = nil
    }

    fileprivate func write(_ bytes: [UInt8]) {
        guard let writer else { return }
        Task {
            try? await writer.write(ByteBuffer(bytes: bytes))
        }
    }

    fileprivate func syncSize() {
        guard let writer else { return }
        let terminal = view.getTerminal()
        let columns = terminal.cols
        let rows = terminal.rows
        Task {
            try? await writer.changeSize(cols: columns, rows: rows, pixelWidth: 0, pixelHeight: 0)
        }
    }
}

extension WorkbenchTerminalSession: TerminalViewDelegate {
    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        Task { @MainActor in self.syncSize() }
    }

    nonisolated func setTerminalTitle(source: TerminalView, title: String) {}

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Array(data)
        Task { @MainActor in self.write(bytes) }
    }

    nonisolated func scrolled(source: TerminalView, position: Double) {}

    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link) else { return }
        Task { @MainActor in UIApplication.shared.open(url) }
    }

    nonisolated func bell(source: TerminalView) {}

    nonisolated func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        Task { @MainActor in UIPasteboard.general.string = text }
    }

    nonisolated func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// All open terminal sessions; they outlive the panel being shown.
@MainActor
final class WorkbenchTerminalStore: ObservableObject {
    @Published private(set) var sessions: [WorkbenchTerminalSession] = []
    @Published var activeID: UUID?

    func sessions(for hostID: UUID) -> [WorkbenchTerminalSession] {
        sessions.filter { $0.hostID == hostID }
    }

    func active(for hostID: UUID) -> WorkbenchTerminalSession? {
        let mine = sessions(for: hostID)
        return mine.first { $0.id == activeID } ?? mine.last
    }

    @discardableResult
    func open(hostID: UUID) -> WorkbenchTerminalSession {
        let number = (sessions(for: hostID).map(\.number).max() ?? 0) + 1
        let session = WorkbenchTerminalSession(hostID: hostID, number: number)
        sessions.append(session)
        activeID = session.id
        return session
    }

    func close(_ session: WorkbenchTerminalSession) {
        session.close()
        sessions.removeAll { $0.id == session.id }
        if activeID == session.id { activeID = sessions(for: session.hostID).last?.id }
    }
}

// MARK: - Views

struct WorkbenchTerminalPanel: View {
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @EnvironmentObject private var terminals: WorkbenchTerminalStore
    @ObservedObject private var hostStore = RemoteHostStore.shared

    var body: some View {
        if case .remote(let hostID) = workbench.host, let host = hostStore.host(id: hostID) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(terminals.sessions(for: hostID)) { session in
                        WorkbenchTerminalChip(
                            session: session,
                            hostName: host.name,
                            isActive: terminals.active(for: hostID)?.id == session.id
                        )
                    }
                    Button {
                        terminals.open(hostID: hostID)
                    } label: {
                        Text(localizable: .workbenchTerminalNew)
                            .font(.system(size: 12.5))
                            .foregroundStyle(WB.text3)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(WB.dashed, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 8)
                    Text(localizable: .workbenchTerminalNote)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WB.text3)
                        .lineLimit(1)
                }
                if let session = terminals.active(for: hostID) {
                    WorkbenchTerminalHost(session: session)
                        .id(session.id)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    terminalPlaceholder
                }
            }
            .onAppear {
                if terminals.sessions(for: hostID).isEmpty { terminals.open(hostID: hostID) }
            }
        } else {
            Text(localizable: .workbenchTerminalLocal)
                .font(.system(size: 14))
                .foregroundStyle(WB.text2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var terminalPlaceholder: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(SwiftUI.Color(red: 0x17 / 255, green: 0x17 / 255, blue: 0x1C / 255))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct WorkbenchTerminalChip: View {
    @ObservedObject var session: WorkbenchTerminalSession
    let hostName: String
    let isActive: Bool

    @EnvironmentObject private var terminals: WorkbenchTerminalStore

    var body: some View {
        HStack(spacing: 6) {
            WBStatusDot(color: dotColor)
            Text(verbatim: "\(hostName) · \(session.number)")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(WB.text)
                .lineLimit(1)
            if case .ended = session.state {
                Button {
                    session.start()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(WB.text2)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(localizable: .workbenchTerminalReconnect))
            }
            Button {
                terminals.close(session)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(WB.text3)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(localizable: .workbenchTerminalClose))
        }
        .padding(.leading, 10)
        .padding(.trailing, 2)
        .frame(minHeight: 30)
        .wbCard(radius: 8, fill: isActive ? WB.surface : SwiftUI.Color.clear, stroke: isActive ? WB.border : WB.hairline)
        .contentShape(Rectangle())
        .onTapGesture { terminals.activeID = session.id }
    }

    private var dotColor: Color {
        switch session.state {
            case .connecting: return WB.warning
            case .running: return WB.online
            case .ended(let message): return message == nil ? WB.offline : WB.danger
        }
    }
}

/// Hosts the session's own TerminalView, so scrollback survives the panel closing.
private struct WorkbenchTerminalHost: UIViewRepresentable {
    let session: WorkbenchTerminalSession

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = session.view.nativeBackgroundColor
        session.view.removeFromSuperview()
        session.view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(session.view)
        NSLayoutConstraint.activate([
            session.view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            session.view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            session.view.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            session.view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
        ])
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
#endif
