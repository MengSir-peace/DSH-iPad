//
//  WorkbenchHostSummary.swift
//  ExcalidrawZ
//
//  几台主机同时显示时状态栏的连接汇总。
//

import SwiftUI

@MainActor
enum WorkbenchHostSummary {
    private static func remotes(in hosts: [WorkbenchHostSelection]) -> [RemoteHost] {
        hosts.compactMap { host in
            guard case .remote(let id) = host else { return nil }
            return RemoteHostStore.shared.host(id: id)
        }
    }

    // MARK: - Status bar

    struct Connection: Equatable {
        var text: String
        var color: Color
        /// The address one connected machine went through; nil with none or several.
        var route: String?
    }

    static func connection(hosts: [WorkbenchHostSelection]) -> Connection {
        connection(remotes(in: hosts).map { ($0.name, RemoteConnectionManager.shared.status(for: $0.id)) })
    }

    /// No machine shown: says so. One: its state in words. Several: how many are
    /// connected, connecting, failed, not connected; red if any failed, amber if any is
    /// still connecting, green when every one is connected.
    static func connection(_ entries: [(name: String, status: RemoteConnectionManager.Status)]) -> Connection {
        guard let only = entries.first else {
            return Connection(text: String(localizable: .workbenchStatusNoHosts), color: WB.offline, route: nil)
        }
        if entries.count == 1 {
            switch only.status {
                case .connected(let address):
                    return Connection(text: String(localizable: .workbenchStatusBarConnected(only.name)), color: WB.online, route: address)
                case .connecting:
                    return Connection(text: String(localizable: .workbenchStatusSSHConnecting(only.name)), color: WB.warning, route: nil)
                case .failed(let message):
                    return Connection(text: "\(only.name) · \(message)", color: WB.danger, route: nil)
                case .disconnected:
                    return Connection(text: "\(only.name) · \(String(localizable: .workbenchStatusDisconnected))", color: WB.offline, route: nil)
            }
        }
        var connected = 0, connecting = 0, failed = 0, disconnected = 0
        for entry in entries {
            switch entry.status {
                case .connected: connected += 1
                case .connecting: connecting += 1
                case .failed: failed += 1
                case .disconnected: disconnected += 1
            }
        }
        var parts: [String] = []
        if connected > 0 { parts.append(String(localizable: .workbenchStatusConnectedCount(String(connected)))) }
        if connecting > 0 { parts.append(String(localizable: .workbenchStatusConnectingCount(String(connecting)))) }
        if failed > 0 { parts.append(String(localizable: .workbenchStatusFailedCount(String(failed)))) }
        if disconnected > 0 { parts.append(String(localizable: .workbenchStatusDisconnectedCount(String(disconnected)))) }
        let color: Color
        if failed > 0 {
            color = WB.danger
        } else if connecting > 0 {
            color = WB.warning
        } else if connected == entries.count {
            color = WB.online
        } else {
            color = WB.offline
        }
        return Connection(text: parts.joined(separator: " · "), color: color, route: nil)
    }
}

#if os(iOS)
/// A drive as a host's card, chip and menu row show it: name, where it keeps its files, the dot
/// and the words for its connection.
struct WorkbenchDriveInfo: Equatable {
    let id: String
    let name: String
    let address: String
    /// One or two words for the chip's hint ("已连接", "连接失败").
    let statusShort: String
    /// Full status: what it holds once connected, a failure's reason.
    let status: String
    let dotColor: Color
    let isFailed: Bool

    @MainActor
    static func make(_ drive: CloudDrive) -> WorkbenchDriveInfo {
        let hub = CloudHub.shared
        let workspace = hub.workspace(ofDrive: drive.id)
        return make(
            drive,
            connection: hub.connection(drive),
            folders: workspace.map { hub.folders(in: $0).count },
            usage: hub.usage(ofDrive: drive.id)
        )
    }

    /// Connected: "已连接 · 3 个文件夹 · 已用 1.2 GB"; otherwise a host's words for the same state.
    static func make(_ drive: CloudDrive, connection: CloudDriveConnection, folders: Int?, usage: CloudUsage?) -> WorkbenchDriveInfo {
        let short: String
        let status: String
        let color: Color
        var failed = false
        switch connection {
            case .connected:
                short = String(localizable: .workbenchStatusShortConnected)
                status = ([String(localizable: .cloudDriveDetail(String(folders ?? 0)))] + (usage.map { [$0.text] } ?? [])).joined(separator: " · ")
                color = WB.online
            case .connecting:
                short = String(localizable: .workbenchStatusConnecting)
                status = short
                color = WB.warning
            case .failed(let message):
                short = String(localizable: .workbenchStatusShortFailed)
                status = message
                color = WB.danger
                failed = true
            case .disconnected:
                short = String(localizable: .workbenchStatusDisconnected)
                status = short
                color = WB.offline
        }
        return WorkbenchDriveInfo(id: drive.id, name: drive.name, address: drive.address, statusShort: short, status: status, dotColor: color, isFailed: failed)
    }
}
#endif
