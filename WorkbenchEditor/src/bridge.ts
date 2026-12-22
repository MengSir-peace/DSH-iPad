// File system bridge: VS Code asks, the native app answers (SFTP for remote hosts,
// the app's own folder for "iPad 本机"). Replies come back through
// WKScriptMessageHandlerWithReply, so every call is a promise.

import {
  FileChangeType,
  FileSystemProviderCapabilities,
  FileSystemProviderError,
  FileSystemProviderErrorCode,
  FileType
} from '@codingame/monaco-vscode-files-service-override'
import type {
  IFileChange,
  IFileDeleteOptions,
  IFileOverwriteOptions,
  IFileSystemProviderWithFileReadWriteCapability,
  IFileWriteOptions,
  IStat,
  IWatchOptions
} from '@codingame/monaco-vscode-files-service-override'
import { Emitter } from '@codingame/monaco-vscode-api/vscode/vs/base/common/event'
import type { URI } from '@codingame/monaco-vscode-api/vscode/vs/base/common/uri'

interface MessageHandler {
  postMessage(message: unknown): Promise<unknown> | void
}

function handler(name: string): MessageHandler | undefined {
  return (window as unknown as { webkit?: { messageHandlers?: Record<string, MessageHandler> } })
    .webkit?.messageHandlers?.[name]
}

export const native = {
  async call<T>(op: string, body: Record<string, unknown>): Promise<T> {
    const target = handler('wbfs')
    if (target == null) throw new Error('ENOENT: not running inside ExcalidrawZ')
    return (await target.postMessage({ op, ...body })) as T
  },
  notify(body: Record<string, unknown>) {
    void handler('wbevent')?.postMessage(body)
  }
}

function toBase64(bytes: Uint8Array): string {
  let binary = ''
  const chunk = 0x8000
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunk))
  }
  return btoa(binary)
}

function fromBase64(text: string): Uint8Array {
  const binary = atob(text)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i)
  return bytes
}

/** Native errors are "CODE: message", e.g. "ENOENT: no such file". */
function translate(error: unknown): Error {
  const message = error instanceof Error ? error.message : String(error)
  const code = message.split(':', 1)[0]
  const map: Record<string, FileSystemProviderErrorCode> = {
    ENOENT: FileSystemProviderErrorCode.FileNotFound,
    EEXIST: FileSystemProviderErrorCode.FileExists,
    EISDIR: FileSystemProviderErrorCode.FileIsADirectory,
    ENOTDIR: FileSystemProviderErrorCode.FileNotADirectory,
    EACCES: FileSystemProviderErrorCode.NoPermissions,
    EROFS: FileSystemProviderErrorCode.NoPermissions,
    EUNAVAILABLE: FileSystemProviderErrorCode.Unavailable
  }
  return FileSystemProviderError.create(message, map[code] ?? FileSystemProviderErrorCode.Unknown)
}

interface NativeStat {
  type: 'file' | 'directory'
  size: number
  mtime: number
  readonly?: boolean
}

export class NativeFileSystemProvider implements IFileSystemProviderWithFileReadWriteCapability {
  readonly capabilities = FileSystemProviderCapabilities.FileReadWrite | FileSystemProviderCapabilities.PathCaseSensitive
  private readonly capabilityEmitter = new Emitter<void>()
  readonly onDidChangeCapabilities = this.capabilityEmitter.event
  private readonly changeEmitter = new Emitter<readonly IFileChange[]>()
  readonly onDidChangeFile = this.changeEmitter.event

  /** Native tells us a file changed elsewhere (the agent wrote it, a download finished). */
  fileChanged(uri: URI) {
    this.changeEmitter.fire([{ type: FileChangeType.UPDATED, resource: uri }])
  }

  watch(_resource: URI, _opts: IWatchOptions) {
    return { dispose() {} }
  }

  async stat(resource: URI): Promise<IStat> {
    try {
      const stat = await native.call<NativeStat>('stat', { path: resource.path })
      return {
        type: stat.type === 'directory' ? FileType.Directory : FileType.File,
        size: stat.size,
        mtime: stat.mtime,
        ctime: stat.mtime,
        permissions: stat.readonly ? 1 : undefined
      }
    } catch (error) {
      throw translate(error)
    }
  }

  async readdir(resource: URI): Promise<[string, FileType][]> {
    try {
      const entries = await native.call<[string, 'file' | 'directory'][]>('readdir', { path: resource.path })
      return entries.map(([name, type]) => [name, type === 'directory' ? FileType.Directory : FileType.File])
    } catch (error) {
      throw translate(error)
    }
  }

  async readFile(resource: URI): Promise<Uint8Array> {
    try {
      return fromBase64(await native.call<string>('read', { path: resource.path }))
    } catch (error) {
      throw translate(error)
    }
  }

  async writeFile(resource: URI, content: Uint8Array, opts: IFileWriteOptions): Promise<void> {
    try {
      await native.call('write', { path: resource.path, data: toBase64(content), create: opts.create, overwrite: opts.overwrite })
    } catch (error) {
      throw translate(error)
    }
  }

  async mkdir(resource: URI): Promise<void> {
    try {
      await native.call('mkdir', { path: resource.path })
    } catch (error) {
      throw translate(error)
    }
  }

  async delete(_resource: URI, _opts: IFileDeleteOptions): Promise<void> {
    throw FileSystemProviderError.create('Delete files from the workbench sidebar', FileSystemProviderErrorCode.NoPermissions)
  }

  async rename(_from: URI, _to: URI, _opts: IFileOverwriteOptions): Promise<void> {
    throw FileSystemProviderError.create('Rename files from the workbench sidebar', FileSystemProviderErrorCode.NoPermissions)
  }
}
