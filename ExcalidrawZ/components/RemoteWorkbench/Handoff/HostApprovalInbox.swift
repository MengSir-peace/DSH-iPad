//
//  HostApprovalInbox.swift
//  ExcalidrawZ
//
//  Approvals waiting in a host's dsh for a conversation this device doesn't hold: one started
//  on the iPad shows up on the Mac, and the other way round. Either device may answer; the
//  first answer counts (the host's plugin keeps each approval until then).
//  Only hosts this device is already connected to are looked at; nothing connects for this.
//

#if os(iOS)
import SwiftUI

@MainActor
final class HostApprovalInbox: ObservableObject {
    static let shared = HostApprovalInbox()

    struct Item: Identifiable, Equatable {
        let hostID: UUID
        let hostName: String
        let approval: DshHostApproval
        var id: String { approval.id }
    }

    @Published private(set) var items: [Item] = []

    private var loop: Task<Void, Never>?
    /// When to look for a host's dsh again, for hosts where none was running.
    private var nextLook: [UUID: Date] = [:]
    private static let pollSeconds: Double = 3
    private static let lookAgainSeconds: TimeInterval = 30

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.round()
                try? await Task.sleep(nanoseconds: UInt64(Self.pollSeconds * 1_000_000_000))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    private func round() async {
        let backend = DshHostBackend.shared
        let connections = RemoteConnectionManager.shared
        // This device's own conversations show their approvals inline.
        let own = Set(HandoffStore.shared.records.values.compactMap { $0.dsh?.sessionID })
        var found: [Item] = []
        for host in RemoteHostStore.shared.hosts where connections.statuses[host.id]?.isConnected == true {
            if !backend.isLinked(host.id) {
                guard (nextLook[host.id] ?? .distantPast) <= Date() else { continue }
                nextLook[host.id] = Date().addingTimeInterval(Self.lookAgainSeconds)
            }
            do {
                guard let link = try await backend.existingLink(hostID: host.id) else { continue }
                let waiting = try await backend.pending(link).approvals
                found += waiting.filter { !own.contains($0.sessionId) }.map { Item(hostID: host.id, hostName: host.name, approval: $0) }
            } catch {
                backend.drop(host.id)
            }
        }
        if found != items { items = found }
    }

    func answer(_ item: Item, allow: Bool) {
        items.removeAll { $0.id == item.id }
        Task {
            do {
                guard let link = try await DshHostBackend.shared.existingLink(hostID: item.hostID) else { return }
                try await DshHostBackend.shared.answer(link, id: item.id, allow: allow)
            } catch {
                // Still waiting on the host: the next round shows it again.
            }
        }
    }
}

/// The inbox's cards, over the workbench's corner.
struct HostApprovalInboxView: View {
    @ObservedObject private var inbox = HostApprovalInbox.shared

    var body: some View {
        if !inbox.items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                // The oldest first; the rest wait their turn.
                ForEach(inbox.items.prefix(2)) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Label {
                            Text(localizable: .dshInboxCaption(item.hostName))
                        } icon: {
                            Image(systemName: "rectangle.on.rectangle")
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WB.text3)
                        WorkbenchRemoteApprovalCard(
                            approval: HandoffStore.remoteApproval(item.approval, conversationID: "", fallbackInput: nil),
                            hostName: item.hostName,
                            sharedWithDevices: true
                        ) { allow in
                            inbox.answer(item, allow: allow)
                        }
                    }
                }
                if inbox.items.count > 2 {
                    Text(localizable: .dshInboxMore(String(inbox.items.count - 2)))
                        .font(.system(size: 12))
                        .foregroundStyle(WB.text3)
                }
            }
            .padding(12)
            .frame(maxWidth: 400)
            .background(RoundedRectangle(cornerRadius: 16).fill(WB.surface).shadow(color: .black.opacity(0.18), radius: 18, y: 6))
            .padding(16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
#endif
