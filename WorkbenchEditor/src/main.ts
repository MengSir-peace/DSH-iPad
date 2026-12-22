// ExcalidrawZ remote workbench: the VS Code engine behind the editor tabs.
//
// Only VS Code's editor area is rendered (no activity bar, side bar, tabs or status
// bar); the native app draws all chrome. Files come from the native side over the
// `wbfs` message handler, using the same paths the agent sees:
//   /remote/<host>/<absolute path>   a file on an SSH host (SFTP, cached natively)
//   /ipad/<path>                     a file in "iPad 本机"
// Native code drives the editor through `window.exz` (open, preview, diff, theme).

import { initialize, LogLevel } from '@codingame/monaco-vscode-api'
import { registerExtension } from '@codingame/monaco-vscode-api/extensions'
import getExtensionServiceOverride, { ExtensionHostKind } from '@codingame/monaco-vscode-extensions-service-override'
import getViewsServiceOverride, { attachPart, Parts } from '@codingame/monaco-vscode-views-service-override'
import getFilesServiceOverride, { registerFileSystemOverlay } from '@codingame/monaco-vscode-files-service-override'
import getModelServiceOverride from '@codingame/monaco-vscode-model-service-override'
import getConfigurationServiceOverride from '@codingame/monaco-vscode-configuration-service-override'
import { initUserConfiguration } from '@codingame/monaco-vscode-configuration-service-override/common'
import getKeybindingsServiceOverride from '@codingame/monaco-vscode-keybindings-service-override'
import getThemeServiceOverride from '@codingame/monaco-vscode-theme-service-override'
import getTextmateServiceOverride from '@codingame/monaco-vscode-textmate-service-override'
import getLanguagesServiceOverride from '@codingame/monaco-vscode-languages-service-override'
import getStorageServiceOverride from '@codingame/monaco-vscode-storage-service-override'
import getLifecycleServiceOverride from '@codingame/monaco-vscode-lifecycle-service-override'
import getEnvironmentServiceOverride from '@codingame/monaco-vscode-environment-service-override'
import getWorkingCopyServiceOverride from '@codingame/monaco-vscode-working-copy-service-override'
import getLogServiceOverride from '@codingame/monaco-vscode-log-service-override'
import getNotificationServiceOverride from '@codingame/monaco-vscode-notifications-service-override'
import getQuickAccessServiceOverride from '@codingame/monaco-vscode-quickaccess-service-override'
import getExtensionGalleryServiceOverride from '@codingame/monaco-vscode-extension-gallery-service-override'
import getPreferencesServiceOverride from '@codingame/monaco-vscode-preferences-service-override'
import getMarkersServiceOverride from '@codingame/monaco-vscode-markers-service-override'
import getWorkspaceTrustOverride from '@codingame/monaco-vscode-workspace-trust-service-override'
import getSearchServiceOverride from '@codingame/monaco-vscode-search-service-override'
import '@codingame/monaco-vscode-theme-defaults-default-extension'
import '@codingame/monaco-vscode-all-language-default-extensions'
import '@codingame/monaco-vscode-markdown-language-features-default-extension'
import '@codingame/monaco-vscode-markdown-math-default-extension'
import '@codingame/monaco-vscode-json-language-features-default-extension'
import '@codingame/monaco-vscode-configuration-editing-default-extension'
import '@codingame/monaco-vscode-media-preview-default-extension'
import 'vscode/localExtensionHost'
import * as vscode from 'vscode'
import { NativeFileSystemProvider, native } from './bridge'

// `new Worker(new URL(…))` lets vite find and bundle each worker; the object is only a holder.
class Worker {
  constructor(public url: string | URL, public options?: WorkerOptions) {}
}
const workers: Record<string, Worker> = {
  editorWorkerService: new Worker(new URL('monaco-editor/esm/vs/editor/editor.worker.js', import.meta.url), { type: 'module' }),
  extensionHostWorkerMain: new Worker(new URL('@codingame/monaco-vscode-api/workers/extensionHost.worker', import.meta.url), { type: 'module' }),
  TextMateWorker: new Worker(new URL('@codingame/monaco-vscode-textmate-service-override/worker', import.meta.url), { type: 'module' }),
  LocalFileSearchWorker: new Worker(new URL('@codingame/monaco-vscode-search-service-override/worker', import.meta.url), { type: 'module' })
}
window.MonacoEnvironment = {
  getWorkerUrl(_moduleId: string, label: string) {
    return workers[label]?.url.toString()
  },
  getWorkerOptions(_moduleId: string, label: string) {
    return workers[label]?.options
  }
}

const params = new URL(document.location.href).searchParams
const isDark = params.get('theme') === 'dark'

await initUserConfiguration(JSON.stringify({
  'workbench.colorTheme': isDark ? 'Default Dark Modern' : 'Default Light Modern',
  'workbench.editor.showTabs': 'none',
  'workbench.startupEditor': 'none',
  'workbench.tips.enabled': false,
  'workbench.editor.enablePreview': false,
  'editor.fontFamily': 'Menlo, ui-monospace, monospace',
  'editor.fontSize': 13,
  'editor.lineHeight': 21,
  'editor.minimap.enabled': false,
  'editor.scrollBeyondLastLine': false,
  'editor.renderLineHighlight': 'line',
  'editor.padding.top': 12,
  'editor.stickyScroll.enabled': false,
  'files.autoSave': 'off',
  'security.workspace.trust.enabled': false,
  'extensions.ignoreRecommendations': true,
  'telemetry.telemetryLevel': 'off',
  'markdown.preview.fontSize': 15,
  'diffEditor.renderSideBySide': true
}))

const provider = new NativeFileSystemProvider()
registerFileSystemOverlay(1, provider)

const container = document.getElementById('editors')!

await initialize(
  {
    ...getLogServiceOverride(),
    ...getExtensionServiceOverride({ enableWorkerExtensionHost: true }),
    ...getFilesServiceOverride(),
    ...getModelServiceOverride(),
    ...getNotificationServiceOverride(),
    ...getConfigurationServiceOverride(),
    ...getKeybindingsServiceOverride(),
    ...getTextmateServiceOverride(),
    ...getThemeServiceOverride(),
    ...getLanguagesServiceOverride(),
    ...getPreferencesServiceOverride(),
    ...getStorageServiceOverride(),
    ...getLifecycleServiceOverride(),
    ...getEnvironmentServiceOverride(),
    ...getWorkingCopyServiceOverride(),
    ...getMarkersServiceOverride(),
    ...getWorkspaceTrustOverride(),
    ...getSearchServiceOverride(),
    ...getExtensionGalleryServiceOverride({ webOnly: true }),
    ...getViewsServiceOverride(),
    ...getQuickAccessServiceOverride({
      isKeybindingConfigurationVisible: () => false,
      shouldUseGlobalPicker: () => true
    })
  },
  document.body,
  {
    developmentOptions: { logLevel: LogLevel.Warning },
    productConfiguration: {
      nameShort: 'ExcalidrawZ',
      nameLong: 'ExcalidrawZ Workbench',
      extensionsGallery: {
        serviceUrl: 'https://open-vsx.org/vscode/gallery',
        resourceUrlTemplate: 'https://open-vsx.org/vscode/unpkg/{publisher}/{name}/{version}/{path}',
        extensionUrlTemplate: 'https://open-vsx.org/vscode/gallery/{publisher}/{name}/latest',
        controlUrl: '',
        nlsBaseUrl: ''
      }
    },
    workspaceProvider: {
      trusted: true,
      async open() { return false },
      workspace: { folderUri: vscode.Uri.file('/') }
    }
  },
  { userHome: vscode.Uri.file('/ipad') }
)

attachPart(Parts.EDITOR_PART, container)

await registerExtension(
  { name: 'workbench-bridge', publisher: 'excalidrawz', version: '1.0.0', engines: { vscode: '*' } },
  ExtensionHostKind.LocalProcess
).setAsDefaultApi()

// MARK: - Native → editor

const uri = (path: string) => vscode.Uri.file(path)

const exz = {
  async open(path: string, options: { line?: number, preview?: boolean } = {}) {
    if (options.preview) {
      await vscode.commands.executeCommand('markdown.showPreview', uri(path))
      return
    }
    const document = await vscode.workspace.openTextDocument(uri(path))
    const editor = await vscode.window.showTextDocument(document, { preview: false })
    if (options.line != null) {
      const position = new vscode.Position(Math.max(0, options.line - 1), 0)
      editor.selection = new vscode.Selection(position, position)
      editor.revealRange(new vscode.Range(position, position), vscode.TextEditorRevealType.InCenter)
    }
  },
  async preview(path: string) {
    await exz.open(path, { preview: true })
  },
  async diff(left: string, right: string, title: string) {
    await vscode.commands.executeCommand('vscode.diff', uri(left), uri(right), title, { preview: false })
  },
  async save() {
    await vscode.commands.executeCommand('workbench.action.files.save')
  },
  /// A file changed outside the editor (agent edit, download): reload it.
  changed(path: string) {
    provider.changed(path, uri)
  },
  async closeAll() {
    await vscode.commands.executeCommand('workbench.action.closeAllEditors')
  },
  async setTheme(dark: boolean) {
    await vscode.workspace.getConfiguration('workbench').update(
      'colorTheme', dark ? 'Default Dark Modern' : 'Default Light Modern', vscode.ConfigurationTarget.Global
    )
  },
  /** A file changed outside the editor (the agent wrote it); reload it. */
  changed(path: string) {
    fileSystem.fileChanged(uri(path))
  },
  /// The current selection, for "发给 Agent".
  selection() {
    const editor = vscode.window.activeTextEditor
    if (editor == null) return null
    return {
      path: editor.document.uri.path,
      startLine: editor.selection.start.line + 1,
      endLine: editor.selection.end.line + 1,
      text: editor.document.getText(editor.selection)
    }
  }
}
;(window as unknown as { exz: typeof exz }).exz = exz

// MARK: - Editor → native

vscode.workspace.onDidChangeTextDocument((event) => {
  native.notify({ event: 'dirty', path: event.document.uri.path, dirty: event.document.isDirty })
})
vscode.workspace.onDidSaveTextDocument((document) => {
  native.notify({ event: 'saved', path: document.uri.path })
})
vscode.window.onDidChangeActiveTextEditor((editor) => {
  native.notify({ event: 'active', path: editor?.document.uri.path ?? null })
})

native.notify({ event: 'ready' })
