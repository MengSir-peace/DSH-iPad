// Sync core shared by the computer and the sandbox: scan a folder, commit a revision that holds
// files and session logs together, and apply another side's revision without losing anything.
import { createHash, randomUUID } from 'node:crypto'
import {
  chmodSync, copyFileSync, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, readlinkSync,
  renameSync, rmSync, rmdirSync, statSync, symlinkSync, writeFileSync,
} from 'node:fs'
import { dirname, extname, isAbsolute, join, relative, resolve, sep } from 'node:path'
import { constants as zlibConstants, zstdCompressSync, zstdDecompressSync } from 'node:zlib'
import { isExcluded, makeFilter } from './scope.mjs'
import { withSessionLock } from './session-lock.mjs'

export const MAX_FILE_BYTES = Number(process.env.RELAY_MAX_FILE_BYTES ?? 2 * 1024 * 1024 * 1024)
const MASS_DELETE_RATIO = 0.5
const MASS_DELETE_MIN_FILES = 10

export const sha256 = data => createHash('sha256').update(data).digest('hex')
const nfc = path => path.normalize('NFC')

export { isExcluded }

/**
 * Entries, tables and sessions compared by what they say, not by the order their keys came in: a
 * table from another side (the iPad, a Linux sandbox) lists the same things in another order.
 */
const sorted = (_, value) => value !== null && typeof value === 'object' && !Array.isArray(value)
  ? Object.fromEntries(Object.entries(value).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)))
  : value
export const sameValue = (a, b) => JSON.stringify(a, sorted) === JSON.stringify(b, sorted)

/**
 * Scan a folder into `path -> entry`, leaving out what `filter` skips. A symlink stays a link, and
 * one that leaves the folder is skipped. `cache` avoids rehashing files whose size and mtime are unchanged.
 */
export function scanFolder(root, cache = new Map(), filter = makeFilter()) {
  const files = {}
  const oversized = []
  const walk = dir => {
    for (const name of readdirSync(dir)) {
      const full = join(dir, name)
      const rel = nfc(relative(root, full).split(sep).join('/'))
      const stat = lstatSync(full)
      if (stat.isDirectory() ? filter.skipDir(rel) : filter.skip(rel)) continue
      if (stat.isSymbolicLink()) {
        const target = readlinkSync(full)
        const landed = resolve(dirname(full), target)
        if (isAbsolute(target) || !(landed === root || landed.startsWith(root + sep))) continue
        files[rel] = { type: 'link', target }
      } else if (stat.isDirectory()) {
        walk(full)
      } else if (stat.isFile()) {
        if (stat.size > MAX_FILE_BYTES) { oversized.push(rel); continue }
        const key = `${stat.size}:${stat.mtimeMs}`
        const cached = cache.get(rel)
        const sha = cached?.key === key ? cached.sha : sha256(readFileSync(full))
        cache.set(rel, { key, sha })
        files[rel] = { type: 'file', sha, size: stat.size, exec: (stat.mode & 0o111) !== 0 }
      }
    }
  }
  walk(root)
  return { files, oversized }
}

const readLogText = path => {
  const raw = readFileSync(path)
  return (path.endsWith('.zstd') ? zstdDecompressSync(raw) : raw).toString('utf8')
}

/**
 * A host keeps a folder in a home of its own, while the cloud and every other host know the folder
 * by the cloud's path. Session logs name the folder by absolute path (`cwd`, the files the Agent
 * touched), so a log is rewritten on its way in and out of such a home. A compressed log comes back
 * as two frames, the header line and the rest, which is how dsh accepts one.
 */
export function mapSessionBytes(name, data, from, to) {
  if (from === to) return data
  const compressed = name.endsWith('.zstd')
  if (!compressed && !/\.(jsonl|json|txt|md|ya?ml)$/.test(name)) return data
  const text = (compressed ? zstdDecompressSync(data) : data).toString('utf8').split(from).join(to)
  if (!compressed) return Buffer.from(text)
  const frame = content => zstdCompressSync(Buffer.from(content), { params: { [zlibConstants.ZSTD_c_checksumFlag]: 1 } })
  const newline = text.indexOf('\n')
  if (newline === -1) return frame(text)
  return Buffer.concat([frame(text.slice(0, newline + 1)), frame(text.slice(newline + 1))])
}

/** dsh's project directory for the same folder seen from another root (nested projects keep their tail). */
export function mapProjectName(project, from, to) {
  if (from === to) return project
  const head = projectNameOf(from).slice(0, -2)
  return project.startsWith(head) ? `${projectNameOf(to).slice(0, -2)}${project.slice(head.length)}` : project
}

const logFileOf = sessionDir => readdirSync(sessionDir)
  .filter(name => /^session(\.v\d+)?\.jsonl(\.zstd)?$/.test(name))
  .sort()
  .at(-1)

/** Facts about one session log for the index the App shows. */
const describeLog = path => describeText(readLogText(path))

function describeText(text) {
  const lines = text.trim().split('\n').filter(Boolean)
  let title = ''
  let named = ''
  let summary = ''
  let lastSeq = -1
  let updatedAt = 0
  let cwd = ''
  for (const line of lines) {
    let event
    try { event = JSON.parse(line) } catch { continue }
    if (cwd === '' && typeof event.cwd === 'string') cwd = event.cwd
    if (typeof event.seq === 'number') lastSeq = Math.max(lastSeq, event.seq)
    if (typeof event.time === 'number') updatedAt = Math.max(updatedAt, event.time)
    const message = event.data?.message
    if (event.type === 'user/message' && title === '') {
      const text = (event.data?.content ?? []).find(block => block.type === 'text')?.text ?? ''
      // A conversation moved from the iPad opens with its transcript; its first request names it.
      const moved = text.startsWith('This conversation started on an iPad') ? /^USER: (.*)$/m.exec(text)?.[1] : undefined
      title = (moved ?? text).slice(0, 60)
    }
    if (event.type === 'session/title' && typeof event.data?.title === 'string') named = event.data.title
    if (event.type === 'assistant/message' && message?.role === 'assistant') {
      const text = (message.content ?? []).filter(block => block.type === 'text').map(block => block.text).join('')
      if (text !== '') summary = text.slice(0, 160)
    }
  }
  return { title: named === '' ? title : named, summary, lastSeq, updatedAt, cwd }
}

/** Attachment object ids a log refers to. Ids are content hashes, so unrelated hex misses harmlessly. */
export function attachmentsOf(logPath, dshHome) {
  const found = new Set()
  for (const match of readLogText(logPath).matchAll(/\b[0-9a-f]{64}\b/g)) {
    if (existsSync(attachmentPath(dshHome, match[0]))) found.add(match[0])
  }
  return [...found]
}

export const attachmentPath = (dshHome, id) => join(dshHome, 'attachments', 'v1', 'objects', id.slice(0, 2), id)

/**
 * Every session whose log belongs to this workspace. `session.lock` stays behind: it is a
 * per-machine flock, and cross-machine exclusion is the lease's job.
 */
export function scanSessions(dshHome, workspacePath) {
  const root = join(dshHome, 'sessions')
  const sessions = {}
  if (!existsSync(root)) return sessions
  // A home like ~/.dsh holds every project on the machine; only look inside this folder's own.
  const own = projectNameOf(workspacePath)
  const nested = `${own.slice(0, -2)}-`
  for (const project of readdirSync(root)) {
    if (project !== own && !project.startsWith(nested)) continue
    const projectDir = join(root, project)
    if (!statSync(projectDir).isDirectory()) continue
    for (const id of readdirSync(projectDir)) {
      const dir = join(projectDir, id)
      if (!statSync(dir).isDirectory()) continue
      const log = logFileOf(dir)
      if (log === undefined) continue
      let facts
      try {
        facts = describeLog(join(dir, log))
      } catch {
        // dsh is mid-write. The revision keeps the last good copy until the next pass.
        sessions[id] = { unreadable: true }
        continue
      }
      if (!inFolder(facts.cwd, workspacePath)) continue
      const files = {}
      const walk = (current, prefix) => {
        for (const name of readdirSync(current)) {
          if (name === 'session.lock') continue
          const full = join(current, name)
          if (statSync(full).isDirectory()) { walk(full, `${prefix}${name}/`); continue }
          const data = readFileSync(full)
          // dsh may append at any moment, so what gets uploaded is the bytes that were hashed.
          files[`${prefix}${name}`] = { sha: sha256(data), size: data.length, data }
        }
      }
      walk(dir, '')
      sessions[id] = {
        project, log, files, title: facts.title, summary: facts.summary, lastSeq: facts.lastSeq, updatedAt: facts.updatedAt,
        attachments: attachmentsOf(join(dir, log), dshHome),
      }
    }
  }
  return sessions
}

/** Ids of the sessions on this machine for a folder, without reading their logs. */
export function sessionIdsOnDisk(dshHome, workspacePath) {
  const root = join(dshHome, 'sessions')
  if (!existsSync(root)) return []
  const own = projectNameOf(workspacePath)
  const nested = `${own.slice(0, -2)}-`
  const ids = []
  for (const project of readdirSync(root)) {
    if (project !== own && !project.startsWith(nested)) continue
    for (const id of readdirSync(join(root, project))) {
      const dir = join(root, project, id)
      const log = statSync(dir).isDirectory() ? logFileOf(dir) : undefined
      if (log === undefined) continue
      try {
        if (inFolder(describeLog(join(dir, log)).cwd, workspacePath)) ids.push(id)
      } catch { /* mid-write; it shows up next time */ }
    }
  }
  return ids
}

/**
 * dsh's name for a working directory's folder (`projectKey` in its session-persistence-jsonl):
 * separators become one `-`, unsafe UTF-16 units become `~XXXX`, and the result is cut at 251.
 */
export function projectNameOf(cwd) {
  let readable = ''
  let separatorRun = false
  for (let i = 0; i < cwd.length; i++) {
    const code = cwd.charCodeAt(i)
    const ch = String.fromCharCode(code)
    if (ch === '/' || ch === '\\' || ch === ':') {
      if (!separatorRun) readable += '-'
      separatorRun = true
    } else {
      readable += ch !== '~' && /^[A-Za-z0-9._-]$/.test(ch) ? ch : `~${code.toString(16).toUpperCase().padStart(4, '0')}`
      separatorRun = false
    }
  }
  return `--${(readable.replace(/^-+/, '') || 'root').slice(0, 251)}--`
}

/** Whether a session that ran in `cwd` belongs to this folder. A folder named like `报告-旧` only looks related. */
const inFolder = (cwd, root) => cwd === root || cwd.startsWith(`${root}/`)

const conflictName = (rel, side, date) => {
  // Local time: this name is what the person reads in the folder.
  const pad = n => String(n).padStart(2, '0')
  const stamp = `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(date.getHours())}${pad(date.getMinutes())}`
  const ext = extname(rel)
  const base = rel.slice(0, rel.length - ext.length)
  return `${base} (${side}的冲突副本 ${stamp})${ext}`
}

const sideNames = { computer: '电脑', cloud: '云端' }

const within = (path, folder) => path === folder || path.startsWith(`${folder}/`)

export class SyncEngine {
  /**
   * `cloudRoot` is the folder's path as the cloud knows it, when this side keeps it somewhere else.
   * `cover` is the part of the workspace this folder holds: everything (the default), the subtree
   * under `prefix` (a Mac's shared folder is one folder of the drive), and never what's under
   * `except` (folders another engine on this side keeps). Commits carry the rest as it was.
   * `sessions: false` leaves session logs to another engine.
   */
  constructor({ client, workspaceId, root, dshHome, holderName, scope, cloudRoot = root, cover = {}, sessions = true, baseName, now = () => new Date(), log = () => {} }) {
    Object.assign(this, { client, workspaceId, root, dshHome, holderName, cloudRoot, now, log, sessions, baseName })
    this.cover = { prefix: cover.prefix ?? '', except: cover.except ?? [] }
    this.scope = scope
    this.filter = this.makeCoverFilter(scope)
    this.cache = new Map()
    this.base = this.loadBase()
    this.base.outside ??= {}
    this.mustPull = false
    // For a home away from the cloud's path: the local bytes a cloud session file became here, so
    // an unchanged log isn't replaced or re-sent for having been rewritten.
    this.shaMap = this.base.shaMap ?? {}
    delete this.base.shaMap
    this.knownBlobs = new Set(Object.values(this.base.files).map(entry => entry.sha).filter(sha => sha !== undefined))
    this.deferredSessions = new Set()
    this.sessionsPending = false
    this.progress = null
    this.conflicts = []
    this.pausedDelete = null
  }

  get baseFile() { return join(this.dshHome, 'relay', `base-${this.baseName ?? this.workspaceId}.json`) }

  /** Whether a path of the workspace is this folder's. */
  covers(path) {
    const { prefix, except } = this.cover
    return (prefix === '' || path.startsWith(`${prefix}/`)) && !except.some(folder => within(path, folder))
  }
  /** A workspace path as a path in this folder, and back. */
  localPath(path) { return this.cover.prefix === '' ? path : path.slice(this.cover.prefix.length + 1) }
  workspacePath(rel) { return this.cover.prefix === '' ? rel : `${this.cover.prefix}/${rel}` }
  /** A revision's files split into this folder's (by local path) and the rest (by workspace path). */
  split(files) {
    const mine = {}
    const outside = {}
    for (const [path, entry] of Object.entries(files)) {
      if (this.covers(path)) mine[this.localPath(path)] = entry
      else outside[path] = entry
    }
    return { mine, outside }
  }
  /** The workspace's files with this folder's as given and the rest as of the base. */
  joined(files) {
    const all = { ...this.base.outside }
    for (const [rel, entry] of Object.entries(files)) all[this.workspacePath(rel)] = entry
    return all
  }
  makeCoverFilter(scope) {
    const filter = makeFilter(scope)
    if (this.cover.except.length === 0) return filter
    // Another engine's folders are skipped here; with no prefix, local paths are workspace paths.
    const foreign = rel => this.cover.except.some(folder => within(rel, folder))
    return { skip: rel => foreign(rel) || filter.skip(rel), skipDir: rel => foreign(rel) || filter.skipDir(rel) }
  }

  /**
   * Another engine on this side takes over some folders, or gives some back. Folders given back
   * aren't on disk here yet, so nothing is committed until a pull has brought them.
   */
  setCover(cover) {
    const all = { ...this.base.outside }
    for (const [rel, entry] of Object.entries(this.base.files)) all[this.workspacePath(rel)] = entry
    const before = new Set(Object.keys(this.base.files).map(rel => this.workspacePath(rel)))
    this.cover = { prefix: cover.prefix ?? this.cover.prefix, except: cover.except ?? this.cover.except }
    this.filter = this.makeCoverFilter(this.scope)
    const { mine, outside } = this.split(all)
    // What this folder didn't have is written by the pull, as if new.
    for (const rel of Object.keys(mine)) if (!before.has(this.workspacePath(rel))) delete mine[rel]
    this.setBase({ ...this.base, files: mine, outside })
    this.mustPull = true
  }

  /** The last revision this folder matched. Without it, anything edited while the daemon was off would look like a conflict. */
  loadBase() {
    try {
      return JSON.parse(readFileSync(this.baseFile, 'utf8'))
    } catch {
      return { rev: 0, files: {}, sessions: {} }
    }
  }

  setBase(base) {
    this.base = base
    const kept = new Set(Object.values(base.sessions ?? {}).flatMap(s => Object.values(s.files ?? {}).map(f => f.sha)))
    for (const sha of Object.keys(this.shaMap)) if (!kept.has(sha)) delete this.shaMap[sha]
    mkdirSync(dirname(this.baseFile), { recursive: true })
    const temp = `${this.baseFile}.${randomUUID()}.tmp`
    writeFileSync(temp, JSON.stringify({ ...base, outside: base.outside ?? {}, ...this.root === this.cloudRoot ? {} : { shaMap: this.shaMap } }), { mode: 0o600 })
    renameSync(temp, this.baseFile)
  }

  toCloud(name, data) { return mapSessionBytes(name, data, this.root, this.cloudRoot) }
  toLocal(name, data) { return mapSessionBytes(name, data, this.cloudRoot, this.root) }
  /** Whether the file on disk is what the revision's entry became here. */
  sameAsEntry(full, sha) {
    if (!existsSync(full)) return false
    const local = sha256(readFileSync(full))
    return local === sha || this.shaMap[sha] === local
  }

  /**
   * Commit the folder and the session logs as one revision. Returns the revision, or null if unchanged.
   * `contributor` is the side without the write right: a person's edits go up, the sessions stay
   * as they are, and files the running Agent has locked wait until the lock is gone.
   */
  async commit({ holder, epoch, includeSessions = true, contributor = false, lockedPaths = new Set(), acceptMassDelete = false }) {
    // Folders this side just took on aren't here yet; committing now would delete them.
    if (this.mustPull) return null
    const { files, oversized } = scanFolder(this.root, this.cache, this.filter)
    this.oversized = oversized
    for (const path of lockedPaths) {
      if (this.base.files[path] === undefined) delete files[path]
      else files[path] = this.base.files[path]
    }
    // A folder that suddenly looks empty is as likely a broken disk as a decision. Ask before it spreads.
    const known = Object.keys(this.base.files).length
    const gone = Object.keys(this.base.files).filter(rel => files[rel] === undefined).length
    if (!acceptMassDelete && !this.confirmedDelete && known >= MASS_DELETE_MIN_FILES && gone / known > MASS_DELETE_RATIO) {
      this.pausedDelete = { rev: this.base.rev, count: gone, total: known, local: true }
      this.log(`paused: ${gone} of ${known} files are gone from this folder`)
      return null
    }
    if (this.pausedDelete?.local === true) this.pausedDelete = null
    this.confirmedDelete = false
    const scanned = includeSessions && !contributor && this.sessions ? this.scanOwnSessions() : null
    const sessions = scanned === null ? this.base.sessions : this.sessionEntries(scanned)
    const attachments = [...new Set(Object.values(sessions).flatMap(s => s.attachments ?? []))]
    const unchanged = sameValue(files, this.base.files) && sameValue(sessions, this.base.sessions)
    if (unchanged) return null

    const upload = async (sha, read) => {
      if (this.knownBlobs.has(sha)) return
      if (!(await this.client.hasBlob(sha))) await this.client.putBlob(sha, read())
      this.knownBlobs.add(sha)
    }
    const pendingFiles = Object.entries(files).filter(([, entry]) => entry.type === 'file' && !this.knownBlobs.has(entry.sha))
    this.progress = { done: 0, total: pendingFiles.length }
    for (const [rel, entry] of pendingFiles) {
      await upload(entry.sha, () => {
        const data = readFileSync(join(this.root, rel))
        // Someone is saving it right now. The next pass gets the settled version.
        if (sha256(data) !== entry.sha) throw Object.assign(new Error(`${rel} changed while reading`), { code: 'file/changed' })
        return data
      })
      this.progress.done += 1
    }
    this.progress = null
    if (scanned !== null) {
      for (const s of Object.values(scanned)) {
        for (const entry of Object.values(s.files ?? {})) await upload(entry.sha, () => entry.data)
      }
    }
    const attachmentEntries = attachments.map(id => {
      const data = readFileSync(attachmentPath(this.dshHome, id))
      return { id, sha: sha256(data), data }
    }).filter(entry => existsSync(attachmentPath(this.dshHome, entry.id)))
    for (const entry of attachmentEntries) await upload(entry.sha, () => entry.data)

    const { rev } = await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/revisions`, {
      parentRev: this.base.rev, holder, epoch, files: this.joined(files), sessions, contributor,
      attachments: attachmentEntries.map(({ id, sha, data }) => ({ id, sha, size: data.length })),
    })
    this.setBase({ rev, files, outside: this.base.outside, sessions })
    this.log(`committed rev ${rev} (${Object.keys(files).length} files, ${Object.keys(sessions).length} sessions)`)
    return rev
  }

  /** This workspace's logs, minus the ones this side can't speak for yet. */
  scanOwnSessions() {
    const scanned = scanSessions(this.dshHome, this.root)
    this.sessionsPending = false
    for (const [id, session] of Object.entries(scanned)) {
      if (session.unreadable === true) {
        delete scanned[id]
        this.sessionsPending = true
      } else if (this.deferredSessions.has(id)) {
        // The local log is behind the revision until it can be replaced. Committing it would lose turns.
        delete scanned[id]
      } else if (this.root !== this.cloudRoot) {
        // What goes up names the folder the way the cloud does.
        session.project = mapProjectName(session.project, this.root, this.cloudRoot)
        session.title = session.title.split(this.root).join(this.cloudRoot)
        session.summary = session.summary.split(this.root).join(this.cloudRoot)
        for (const [rel, entry] of Object.entries(session.files)) {
          const data = this.toCloud(rel, entry.data)
          const sha = sha256(data)
          this.shaMap[sha] = entry.sha
          session.files[rel] = { sha, size: data.length, data }
        }
      }
    }
    return scanned
  }

  /** The revision's session table. A log that wasn't readable or is waiting to be replaced keeps its last entry. */
  sessionEntries(scanned) {
    const entries = Object.fromEntries(Object.entries(scanned).map(([id, s]) => [id, {
      project: s.project, log: s.log, title: s.title, summary: s.summary, lastSeq: s.lastSeq, updatedAt: s.updatedAt,
      attachments: s.attachments, files: Object.fromEntries(Object.entries(s.files).map(([k, v]) => [k, { sha: v.sha, size: v.size }])),
    }]))
    for (const [id, session] of Object.entries(this.base.sessions)) {
      if (entries[id] === undefined && (this.deferredSessions.has(id) || this.sessionsPending)) entries[id] = session
    }
    return entries
  }

  setScope(scope) {
    this.scope = scope
    this.filter = this.makeCoverFilter(scope)
  }

  /** The person said no to a paused delete. Local files stay, and the next commit puts them back. */
  async keepFilesAgainstDelete() {
    const paused = this.pausedDelete
    if (paused === null) return
    this.pausedDelete = null
    if (paused.local === true) {
      for (const [rel, entry] of Object.entries(this.base.files)) {
        const full = join(this.root, rel)
        if (!existsSync(full)) await this.writeEntry(full, entry)
      }
      return
    }
    const target = await this.client.json('GET', `/v1/workspaces/${this.workspaceId}/revisions/latest`)
    const { mine, outside } = this.split(target.files)
    this.setBase({ rev: target.rev, files: mine, outside, sessions: target.sessions })
  }

  /** Bring the folder and the session logs to the latest revision. */
  async pull({ acceptMassDelete = false } = {}) {
    if (acceptMassDelete && this.pausedDelete?.local === true) {
      this.confirmedDelete = true
      this.pausedDelete = null
    }
    const latest = await this.client.json('GET', `/v1/workspaces/${this.workspaceId}/revisions/latest`)
    const { mine, outside } = this.split(latest.files)
    // From here on the target is this folder's part of the revision, by local path.
    const target = { ...latest, files: mine }
    if (target.rev === 0 || (target.rev === this.base.rev && !this.mustPull)) {
      if (!sameValue(outside, this.base.outside)) this.setBase({ ...this.base, outside })
      // An empty workspace has nothing to bring.
      this.mustPull = false
      // A copy left by an older layout still stops dsh from starting, new revision or not.
      if (this.sessions) {
        const sessionsRoot = join(this.dshHome, 'sessions')
        for (const [id, session] of Object.entries(target.sessions ?? {})) {
          this.setAsideElsewhere(sessionsRoot, join(sessionsRoot, mapProjectName(session.project, this.cloudRoot, this.root), id), id)
        }
      }
      // Nothing new, but a log that was busy earlier may be free now.
      const retried = this.deferredSessions.size > 0 && this.sessions ? await this.applySessions(target) : { conflicts: [] }
      this.conflicts.push(...retried.conflicts)
      return { rev: target.rev, changed: false, conflicts: retried.conflicts, deferred: [...this.deferredSessions] }
    }
    const { files: local } = scanFolder(this.root, this.cache, this.filter)
    const conflicts = []

    const removals = Object.keys(local).filter(rel => target.files[rel] === undefined && this.base.files[rel] !== undefined)
    const known = Object.keys(this.base.files).length
    if (!acceptMassDelete && known >= MASS_DELETE_MIN_FILES && removals.length / known > MASS_DELETE_RATIO) {
      this.pausedDelete = { rev: target.rev, count: removals.length, total: known }
      this.log(`paused: revision ${target.rev} deletes ${removals.length} of ${known} files`)
      return { rev: this.base.rev, changed: false, paused: this.pausedDelete, conflicts }
    }
    this.pausedDelete = null

    for (const rel of removals) {
      const full = join(this.root, rel)
      const changedHere = !sameValue(local[rel], this.base.files[rel])
      // Delete against modify keeps the modified file; it goes back up with the next commit.
      if (changedHere) { conflicts.push({ path: rel, kind: 'kept-modified' }); continue }
      rmSync(full, { force: true })
      this.pruneEmptyDirs(dirname(full))
    }

    for (const [rel, entry] of Object.entries(target.files)) {
      const here = local[rel]
      const same = here !== undefined && sameValue(here, entry)
      if (same) continue
      const baseEntry = this.base.files[rel]
      // The other side didn't touch it: whatever differs here is this side's own unsaved work.
      if (baseEntry !== undefined && sameValue(entry, baseEntry)) continue
      const changedHere = here !== undefined && !sameValue(here, baseEntry)
      const full = this.resolveCase(rel, target.files, conflicts)
      if (changedHere) {
        const copy = conflictName(rel, sideNames[this.holderName] ?? this.holderName, this.now())
        copyFileSync(join(this.root, rel), join(this.root, copy))
        conflicts.push({ path: rel, kind: 'both-changed', copy })
      }
      await this.writeEntry(full, entry)
    }

    const sessionResult = this.sessions ? await this.applySessions(target) : { conflicts: [] }
    this.setBase({ rev: target.rev, files: target.files, outside, sessions: target.sessions })
    this.mustPull = false
    this.conflicts.push(...conflicts, ...sessionResult.conflicts)
    this.log(`applied rev ${target.rev} (${conflicts.length} conflicts)`)
    return { rev: target.rev, changed: true, conflicts: [...conflicts, ...sessionResult.conflicts], deferred: [...this.deferredSessions] }
  }

  /** Linux allows `A.txt` next to `a.txt`; default APFS does not. Keep both under distinct names. */
  resolveCase(rel, files, conflicts) {
    const full = join(this.root, rel)
    if (process.platform !== 'darwin') return full
    const lower = rel.toLowerCase()
    const twin = Object.keys(files).find(other => other !== rel && other.toLowerCase() === lower)
    if (twin === undefined || rel < twin) return full
    const renamed = conflictName(rel, '大小写', this.now())
    conflicts.push({ path: rel, kind: 'case-collision', copy: renamed })
    return join(this.root, renamed)
  }

  async writeEntry(full, entry) {
    mkdirSync(dirname(full), { recursive: true })
    if (entry.type === 'link') {
      rmSync(full, { force: true })
      symlinkSync(entry.target, full)
      return
    }
    const temp = join(dirname(full), `.relay-${randomUUID()}.tmp`)
    writeFileSync(temp, await this.client.getBlob(entry.sha))
    chmodSync(temp, entry.exec ? 0o755 : 0o644)
    renameSync(temp, full)
    const stat = statSync(full)
    this.cache.set(relative(this.root, full).split(sep).join('/').normalize('NFC'), { key: `${stat.size}:${stat.mtimeMs}`, sha: entry.sha })
  }

  async applySessions(target) {
    const conflicts = []
    const sessionsRoot = join(this.dshHome, 'sessions')
    for (const { id, sha } of target.attachments ?? []) {
      const path = attachmentPath(this.dshHome, id)
      if (existsSync(path)) continue
      mkdirSync(dirname(path), { recursive: true })
      const temp = `${path}.${randomUUID()}.tmp`
      writeFileSync(temp, await this.client.getBlob(sha))
      renameSync(temp, path)
    }
    // Retries are logs another side did change, waiting for dsh to let go of them here.
    const retrying = new Set(this.deferredSessions)
    this.deferredSessions.clear()
    for (const [id, session] of Object.entries(target.sessions)) {
      const dir = join(sessionsRoot, mapProjectName(session.project, this.cloudRoot, this.root), id)
      this.setAsideElsewhere(sessionsRoot, dir, id)
      const current = rel => this.sameAsEntry(join(dir, rel), session.files[rel].sha)
      if (Object.keys(session.files).every(current)) continue
      // The other side didn't touch it, as when a person only edited files: whatever is newer here
      // is this side's own turns, which its next commit sends. Replacing it would lose them.
      const untouched = !retrying.has(id) && sameValue(session, this.base.sessions[id]) && existsSync(join(dir, session.log))
      if (untouched) continue
      const replace = () => this.replaceSession(id, session, dir, conflicts)
      // A session new to this machine has no writer; otherwise hold dsh off for the whole replacement.
      const held = existsSync(join(dir, session.log)) ? (await withSessionLock(dir, replace)).held : (await replace(), true)
      if (!held) {
        this.log(`session ${id} is held by dsh; will replace it when it's free`)
        this.deferredSessions.add(id)
      }
    }
    return { conflicts }
  }

  /**
   * dsh refuses to start while one session id sits in two project folders. A session that moved
   * (a folder taken into the drive, a home elsewhere) leaves its older copy aside, not deleted.
   */
  setAsideElsewhere(sessionsRoot, dir, id) {
    if (!existsSync(sessionsRoot)) return
    for (const project of readdirSync(sessionsRoot)) {
      const other = join(sessionsRoot, project, id)
      if (other === dir || !existsSync(other)) continue
      const aside = join(this.dshHome, 'relay', 'superseded', project, id)
      mkdirSync(dirname(aside), { recursive: true })
      rmSync(aside, { recursive: true, force: true })
      renameSync(other, aside)
      this.log(`session ${id} moved here; its copy under ${project} is kept in relay/superseded`)
    }
  }

  async replaceSession(id, session, dir, conflicts) {
    const logPath = join(dir, session.log)
    if (existsSync(logPath)) {
      const incoming = this.toLocal(session.log, await this.client.getBlob(session.files[session.log].sha))
      if (!this.isPrefix(logPath, incoming, session.log)) {
        conflicts.push({ path: id, kind: 'session-diverged', copy: this.saveBranch(id, session, logPath) })
      }
    }
    for (const [rel, entry] of Object.entries(session.files)) {
      const full = join(dir, rel)
      mkdirSync(dirname(full), { recursive: true })
      if (this.sameAsEntry(full, entry.sha)) continue
      const data = this.toLocal(rel, await this.client.getBlob(entry.sha))
      if (this.root !== this.cloudRoot) this.shaMap[entry.sha] = sha256(data)
      const temp = join(dirname(full), `.relay-${randomUUID()}.tmp`)
      writeFileSync(temp, data)
      renameSync(temp, full)
    }
  }

  /**
   * Both sides wrote turns. The incoming log stays the main line, and this side's becomes a task of
   * its own, with a new id and a title saying where it came from. Returns that id.
   */
  saveBranch(id, session, logPath) {
    const branch = `session-${randomUUID()}`
    const dir = join(this.dshHome, 'sessions', mapProjectName(session.project, this.cloudRoot, this.root), branch)
    const text = readLogText(logPath).replaceAll(id, branch)
    const lines = text.trim().split('\n')
    const seqs = lines.flatMap(line => {
      try {
        const seq = JSON.parse(line).seq
        return typeof seq === 'number' ? [seq] : []
      } catch {
        return []
      }
    })
    const name = describeText(text).title || sideNames[this.holderName]
    lines.push(JSON.stringify({
      type: 'session/title',
      seq: Math.max(-1, ...seqs) + 1,
      time: this.now().getTime(),
      data: { title: `${name}（${sideNames[this.holderName] ?? this.holderName}的分支）`, messageSeqs: [], source: { kind: 'user' } },
    }))
    mkdirSync(dir, { recursive: true, mode: 0o700 })
    const [header, ...events] = lines
    // dsh refuses a compressed log unless the first frame is exactly the header line.
    const frame = content => zstdCompressSync(Buffer.from(content), { params: { [zlibConstants.ZSTD_c_checksumFlag]: 1 } })
    writeFileSync(join(dir, session.log), session.log.endsWith('.zstd')
      ? Buffer.concat([frame(`${header}\n`), frame(`${events.join('\n')}\n`)])
      : `${lines.join('\n')}\n`)
    this.log(`both sides wrote to ${id}; this side's turns are now ${branch}`)
    return branch
  }

  /** The new log must extend the local one; anything else means both sides wrote turns. */
  isPrefix(logPath, incoming, name) {
    const here = readLogText(logPath)
    const there = (name.endsWith('.zstd') ? zstdDecompressSync(incoming) : incoming).toString('utf8')
    return there.startsWith(here)
  }

  pruneEmptyDirs(dir) {
    let current = dir
    while (current !== this.root && current.startsWith(this.root)) {
      try { rmdirSync(current) } catch { return }
      current = dirname(current)
    }
  }
}
