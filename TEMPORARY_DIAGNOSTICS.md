# Temporary Diagnostics (临时性能诊断)

> **临时模块。** 这是为排查 Xcode 调试性能问题而加入的临时日志能力，功能开发完成后应整体删除。
> 所有代码都以 `#if DEBUG || TEMP_DIAGNOSTICS` 保护；正式发布（未定义该标志）不会编译进产物。

## 目的

- 脱离 Xcode 调试器记录日志，降低调试器/控制台抓取带来的性能干扰。
- 日志写入本地文件，支持导出与分享，便于离线分析。
- 不接入 Core Data、文件历史、云同步等业务存储。

## 组成

| 文件 | 职责 |
|---|---|
| `DiagnosticLogStore.swift` | 线程安全的有界缓冲、批量写盘、轮转/清理、导出、统计 |
| `DiagnosticLogHandler.swift` | `swift-log` 后端，把日志路由到 Store |
| `DiagnosticRedactor.swift` | 敏感信息脱敏与截断 |
| `TemporaryDiagnostics.swift` | 运行时开关、`swift-log` bootstrap、结构化事件 API |
| `TemporaryDiagnosticsSettingsView.swift` | 设置页 UI（开关/状态/导出/清空） |
| `DiagnosticTrace.swift` | 生命周期事件（崩溃捕获就绪、前后台、内存采样），毫秒时间戳，仅 DEBUG |

数据流：

```
现有 Logger.* ──┐
              ├─ 级别/分类过滤 → 脱敏 → 有界缓冲 → 串行队列批量写 JSONL
Web console ──┘                                       ↓
                                          Application Support/TemporaryDiagnostics
                                                      ↓
                                                   导出 / 分享
```

## 性能约定

- 调用方只做：级别/分类判断、脱敏、加锁 append；不做 IO、不创建 `Task`。
- JSON 编码与写盘在私有串行队列按批进行（默认 128 条或每 1 秒）。
- 缓冲上限 4096 条；溢出时丢弃并计数，不阻塞业务。
- 单文件 5 MB、总量 30 MB、最多 12 个文件，超出清理最旧文件。
- 记录时默认**不**镜像到控制台；镜像开关独立控制。

## 使用

1. 设置 → General → **Temporary Diagnostics**；iPad 远程工作台里点左栏标题右侧的齿轮即可打开。
2. 打开「记录到文件」，选择最低级别。
3. 复现问题，然后点「导出日志」。
4. 用「分享导出文件」导出 `.jsonl`。

### 在优化构建中启用

`Debug` 构建默认包含该模块。若要在 Release/优化构建中复现性能问题，临时在
Build Settings → `SWIFT_ACTIVE_COMPILATION_CONDITIONS` 增加 `TEMP_DIAGNOSTICS`，
并**不要**通过 Xcode 调试器运行（直接启动 app，或使用 Instruments）。

## 结构化事件

关键路径会写入轻量事件（不含正文）：

- `remote.ssh.probe.finished` / `remote.ssh.probe.failed` / `remote.ssh.connect.finished` / `remote.ssh.connect.failed`（地址、端口、耗时、错误原因和原始错误）

新增埋点：

```swift
#if DEBUG || TEMP_DIAGNOSTICS
DiagnosticLogStore.shared.event(
    "your.event",
    category: "remote",
    metrics: ["durationMs": "...", "bytes": "..."]
)
#endif
```

## 隐私

默认只记录耗时、数量、字节数等指标；`DiagnosticRedactor` 会移除
Bearer token、`token=...`、`room=`、URL query、data URL、长 base64。
**不要**把未脱敏的任意字符串直接写入日志。

## 删除清单

排查完成后：

1. 删除整个目录 `ExcalidrawZ/Debug/TemporaryDiagnostics/` 以及本文件 `TEMPORARY_DIAGNOSTICS.md`。
2. `ExcalidrawZApp.swift`：恢复原来的 `LoggingSystem.bootstrap { ... }`，
   删除 `#if DEBUG || TEMP_DIAGNOSTICS TemporaryDiagnosticsBootstrap.install() #else ... #endif`。
3. `GeneralSettingsView.swift`：删除 `TemporaryDiagnosticsSettingsSection()` 及其 `#if` 块。
   `AIEngine/Remote/RemoteSSHSession.swift`：删除 `logAttempt` 及其调用（`remote.ssh.*` 事件）。
4. `CrashCapture.swift` 里的 `DiagnosticTrace.*` 调用随目录一起删掉。
5. 如需在 Release 启用过 `TEMP_DIAGNOSTICS`，从 Build Settings 移除。
6. 设备上删除应用内 `TemporaryDiagnostics` 目录（或在删除前用「清空日志」）。
