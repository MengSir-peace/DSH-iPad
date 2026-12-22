//
//  TemporaryDiagnosticsSettingsView.swift
//  ExcalidrawZ
//
//  TEMPORARY diagnostics UI. Delete together with TemporaryDiagnostics/.
//

#if DEBUG || TEMP_DIAGNOSTICS

import SwiftUI

struct TemporaryDiagnosticsSettingsSection: View {
    @ObservedObject private var controller = TemporaryDiagnosticsController.shared
    @State private var isClearConfirmationPresented = false

    private var recordingBinding: Binding<Bool> {
        Binding(
            get: { controller.isRecording },
            set: { controller.setRecording($0) }
        )
    }

    private var isBusy: Bool {
        controller.isExporting || controller.isClearing
    }

    var body: some View {
        Section {
            Toggle("记录到文件", isOn: recordingBinding)

            Toggle("镜像到控制台", isOn: $controller.consoleMirrorEnabled)

            Toggle("转发 Web console 全部级别", isOn: $controller.consoleVerboseEnabled)

            Picker("最低级别", selection: $controller.minimumLevel) {
                ForEach(DiagnosticMinimumLevel.allCases) { level in
                    Text(level.title).tag(level)
                }
            }

            statsRow

            if let error = controller.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Temporary Diagnostics")
        } footer: {
            Text("临时性能诊断：日志写入应用私有目录，不参与云同步。排查完成后请删除 Debug/TemporaryDiagnostics。")
                .font(.footnote)
        }
        .onAppear {
            controller.refreshStats()
        }

        Section {
            actionRow {
                controller.export()
            } label: {
                Label("导出日志", systemImage: "square.and.arrow.down")
            }
            .disabled(isBusy)

            if let url = controller.lastExportURL {
                ShareLink(item: url) {
                    actionLabel {
                        Label("分享导出文件", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(isBusy)
            }
        } header: {
            Text("导出")
        }

        Section {
            actionRow {
                isClearConfirmationPresented = true
            } label: {
                Label("清空日志", systemImage: "trash")
                    .foregroundStyle(.red)
            }
            .disabled(isBusy)
            .confirmationDialog(
                "确认清空日志？",
                isPresented: $isClearConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button("清空日志", role: .destructive) {
                    controller.clear()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除已记录的日志及待写入日志，且无法恢复。")
            }
        } header: {
            Text("日志清理")
        } footer: {
            Text("清空会删除已记录日志及待写入日志，无法恢复。")
                .font(.footnote)
        }
    }

    private func actionRow(
        action: @escaping () -> Void,
        @ViewBuilder label: () -> some View
    ) -> some View {
        Button(action: action) {
            actionLabel {
                label()
            }
        }
        .buttonStyle(.borderless)
    }

    private func actionLabel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
    }

    private var statsRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("状态：\(controller.stats.isRecording ? "记录中" : "已停止")")
            Text("已用空间：\(controller.stats.totalBytes.formatted(.byteCount(style: .file))) · 文件 \(controller.stats.fileCount) 个")
            Text("待写入 \(controller.stats.pendingRecords) 条 · 丢弃 \(controller.stats.droppedRecords) 条")
            if let lastError = controller.stats.lastError {
                Text("最近错误：\(lastError)")
                    .foregroundStyle(.red)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#endif
