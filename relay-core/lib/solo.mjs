// The drive kept in OSS with no control plane: what a sandbox's agent asks the control plane for,
// answered from the bucket itself. Each object has one writer, or is written once (`create`), so
// two writers never overwrite each other. See ../SOLO.md for the layout.
//
// The agent talks to this as it would to a control plane: `json(method, path, body)` and the
// blob calls. Only the routes a cloud agent uses are here.
import { randomUUID } from 'node:crypto'
import { readFileSync, statSync, writeFileSync } from 'node:fs'
import { zstdDecompressSync } from 'node:zlib'
import { OssBucket } from './oss.mjs'
import { sha256 } from './sync.mjs'

const POLL_MS = Number(process.env.RELAY_SOLO_POLL_MS ?? 3000)
const DEVICES_EVERY_MS = Number(process.env.RELAY_SOLO_DEVICES_MS ?? 30_000)
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))

export const pad = n => String(n).padStart(10, '0')
export const numberOf = key => Number(/(\d{10})(?:\.json|\/)?$/.exec(key)?.[1] ?? 0)

/** Where everything of one drive lives, under the bucket prefix. Swift has the same (SoloLayout). */
export class SoloLayout {
  constructor(prefix) {
    this.prefix = prefix.replace(/\/+$/, '')
    this.drive = `${this.prefix}/drive`
  }

  blob(sha) { return `${this.prefix}/blobs/${sha}` }
  get revisions() { return `${this.drive}/revisions/` }
  revision(rev) { return `${this.revisions}${pad(rev)}.json` }
  get head() { return `${this.drive}/head.json` }
  get gens() { return `${this.drive}/gens/` }
  gen(n) { return `${this.gens}${pad(n)}.json` }
  cloud(n) { return `${this.drive}/cloud/${pad(n)}/` }
  get folders() { return `${this.drive}/folders/` }
  folder(name) { return `${this.folders}${encodeURIComponent(name)}` }
  get notices() { return `${this.drive}/notices/` }
  notice(id) { return `${this.notices}${id}.json` }
  resolved(id) { return `${this.notices}${id}.resolved.json` }
  plainLog(sha) { return `${this.drive}/plain/${sha}.jsonl` }
  get devices() { return `${this.prefix}/devices/` }
}

const httpError = (status, code, details = {}) => Object.assign(new Error(code), { status, code, details: { error: code, ...details } })

export class SoloControl {
  /**
   * config: { bucket, region, prefix, driveId, gen, path, title?, internal?, endpoint?, credentialsFile?,
   * credentials?, authorizedKeysFile? }. The credentials come from the file when there is one, read again
   * when it changes: the device that started the sandbox renews temporary ones there.
   */
  constructor(config, { log = message => console.log(`[solo] ${message}`) } = {}) {
    this.config = config
    this.log = log
    this.layout = new SoloLayout(config.prefix)
    this.gen = Number(config.gen)
    this.oss = new OssBucket({
      bucket: config.bucket, region: config.region, internal: config.internal === true, endpoint: config.endpoint,
      credentials: () => this.credentials(),
    })
    this.seq = 0
    this.events = []
    this.head = 0
    this.revisionCache = new Map()
    this.locks = {}
    this.activity = { running: [], pending: {} }
    this.notices = new Map()
    this.seenResolved = new Set()
    this.knownPlain = new Set()
    this.folderNames = null
    this.newerGen = null
    this.devicesAt = 0
    this.deviceKeys = null
    this.writing = Promise.resolve()
  }

  credentials() {
    if (this.config.credentialsFile === undefined) return this.config.credentials
    const mtime = statSync(this.config.credentialsFile).mtimeMs
    if (this.cachedCredentials === undefined || mtime !== this.credentialsMtime) {
      this.cachedCredentials = JSON.parse(readFileSync(this.config.credentialsFile, 'utf8'))
      this.credentialsMtime = mtime
    }
    return this.cachedCredentials
  }

  get lease() { return { holder: 'cloud', epoch: this.gen, expiresAt: 0 } }

  async view() {
    // What the agent is about to make: changes from here on come as `drive/folders` events.
    this.folderNames = await this.listFolders()
    return {
      id: this.config.driveId, kind: 'drive', path: this.config.path, title: this.config.title ?? this.config.path.split('/').at(-1),
      rev: await this.findHead(), lease: this.lease, activity: null, handoff: null, notices: [], folders: this.folderNames,
    }
  }

  // MARK: The routes a cloud agent calls

  async json(method, path, body = {}) {
    const url = new URL(path, 'http://solo.local')
    const route = `${method} ${url.pathname.replace(/^\/v1\/workspaces\/[^/]+/, '/v1/workspaces/:id')}`
    if (route === 'POST /v1/workspaces' || route === 'GET /v1/workspaces/:id') return this.view()
    if (route === 'GET /v1/events') return this.waitForEvents(Number(url.searchParams.get('after') ?? 0), Number(url.searchParams.get('waitMs') ?? 0))
    if (route === 'POST /v1/workspaces/:id/lease/claim') {
      await this.requireLatestGen('lease/held')
      return this.lease
    }
    if (route === 'POST /v1/workspaces/:id/lease/heartbeat') {
      await this.requireLatestGen('lease/stale')
      await this.pollDevices()
      return this.lease
    }
    if (route === 'POST /v1/workspaces/:id/activity') {
      this.activity = { running: body.running ?? [], pending: body.pending ?? {} }
      await this.writeActivity()
      return { ok: true }
    }
    if (route === 'POST /v1/workspaces/:id/locks') {
      if (this.newerGen !== null) throw httpError(409, 'lease/stale', { holder: `gen-${this.newerGen}`, epoch: this.newerGen })
      const current = this.locks[body.path]
      if (current !== undefined && current.owner !== body.owner) throw httpError(409, 'lock/held', { owner: current.owner })
      this.locks[body.path] = { owner: body.owner, at: Date.now() }
      await this.writeActivity()
      return { ok: true }
    }
    if (route === 'POST /v1/workspaces/:id/locks/release') {
      this.locks = {}
      await this.writeActivity()
      return { ok: true }
    }
    if (route === 'POST /v1/workspaces/:id/revisions') return this.commit(body)
    if (route === 'GET /v1/workspaces/:id/revisions/latest') return this.latest()
    if (route === 'POST /v1/workspaces/:id/notices') return this.addNotice(body)
    const resolve = /^\/v1\/workspaces\/[^/]+\/notices\/([^/]+)\/resolve$/.exec(url.pathname)
    if (method === 'POST' && resolve !== null) {
      await this.oss.putJson(this.layout.resolved(resolve[1]), { action: body.action, at: Date.now() })
      this.seenResolved.add(resolve[1])
      return { ok: true }
    }
    if (route === 'POST /v1/workspaces/:id/sandbox/ready') {
      await this.oss.putJson(`${this.layout.cloud(this.gen)}ready.json`, { ...body, at: Date.now() })
      return { ok: true }
    }
    // Nobody to push to and no handoffs without a control plane: the device watches the bucket.
    if (route === 'POST /v1/workspaces/:id/notify' || url.pathname.includes('/handoff/')) return { ok: true }
    throw httpError(404, 'route/not-found', { route })
  }

  /** The latest claim is this sandbox's: a newer one means a device started another and this one must stop writing. */
  async requireLatestGen(code) {
    const newer = await this.oss.list(this.layout.gens, { marker: this.layout.gen(this.gen), limit: 1 })
    if (newer.length > 0) {
      this.newerGen = numberOf(newer[0].key)
      throw httpError(409, code, { holder: `gen-${this.newerGen}`, epoch: this.newerGen })
    }
  }

  // MARK: Revisions

  /** The newest revision number. Counts on from what is known: revisions are only ever added. */
  async findHead() {
    if (this.head === 0) {
      const hint = await this.oss.getJson(this.layout.head).catch(() => null)
      if (Number.isInteger(hint?.rev) && hint.rev > 0 && await this.oss.has(this.layout.revision(hint.rev))) this.head = hint.rev
    }
    const newer = await this.oss.list(this.layout.revisions, this.head === 0 ? {} : { marker: this.layout.revision(this.head) })
    for (const { key } of newer) this.head = Math.max(this.head, numberOf(key))
    return this.head
  }

  async readRevision(rev) {
    const cached = this.revisionCache.get(rev)
    if (cached !== undefined) return cached
    const revision = await this.oss.getJson(this.layout.revision(rev))
    if (revision === null) throw httpError(404, 'revision/not-found')
    this.revisionCache.clear()
    this.revisionCache.set(rev, revision)
    return revision
  }

  async latest() {
    const rev = await this.findHead()
    return rev === 0 ? { rev: 0, files: {}, sessions: {}, attachments: [] } : this.readRevision(rev)
  }

  async commit(body) {
    await this.requireLatestGen('lease/stale')
    const parentRev = Number(body.parentRev)
    if (parentRev < this.head) throw httpError(409, 'revision/behind', { rev: this.head })
    const sessions = body.sessions ?? {}
    await this.writePlainLogs(sessions)
    const rev = parentRev + 1
    const revision = {
      rev, parentRev, holder: body.holder, epoch: this.gen, createdAt: Date.now(),
      files: body.files, sessions, attachments: body.attachments ?? [],
    }
    try {
      await this.oss.putJson(this.layout.revision(rev), revision, { create: true })
    } catch (error) {
      if (error.code !== 'object/exists') throw error
      throw httpError(409, 'revision/behind', { rev: await this.findHead() })
    }
    this.head = rev
    this.revisionCache.clear()
    this.revisionCache.set(rev, revision)
    await this.oss.putJson(this.layout.head, { rev }).catch(error => this.log(`head hint: ${error.message}`))
    return { rev }
  }

  /**
   * dsh keeps a session's log compressed. A device reading a task while no sandbox runs can't undo
   * zstd, so each compressed log also goes up as plain text, next to the revisions.
   */
  async writePlainLogs(sessions) {
    for (const session of Object.values(sessions)) {
      const entry = session.files?.[session.log]
      if (entry?.sha === undefined || !String(session.log).endsWith('.zstd') || this.knownPlain.has(entry.sha)) continue
      const key = this.layout.plainLog(entry.sha)
      if (!(await this.oss.has(key))) await this.oss.put(key, zstdDecompressSync(await this.getBlob(entry.sha)), { type: 'application/x-ndjson' })
      this.knownPlain.add(entry.sha)
    }
  }

  // MARK: Blobs

  async hasBlob(sha) { return this.oss.has(this.layout.blob(sha)) }
  async putBlob(sha, data) { await this.oss.put(this.layout.blob(sha), data) }
  async getBlob(sha) {
    const data = await this.oss.get(this.layout.blob(sha))
    if (data === null) throw new Error(`blob download failed: ${sha.slice(0, 12)} missing`)
    if (sha256(data) !== sha) throw Object.assign(new Error(`blob ${sha.slice(0, 12)} came back different`), { code: 'blob/corrupt' })
    return data
  }

  // MARK: What this sandbox reports

  /** Running turns, what waits on a person, and the files its Agent is writing: devices read this. */
  writeActivity() {
    const value = { gen: this.gen, running: this.activity.running, pending: this.activity.pending, locks: Object.fromEntries(Object.entries(this.locks).map(([path, lock]) => [path, lock.owner])), at: Date.now() }
    this.writing = this.writing.then(() => this.oss.putJson(`${this.layout.cloud(this.gen)}activity.json`, value))
      .catch(error => this.log(`activity: ${error.message}`))
    return this.writing
  }

  async addNotice(body) {
    const same = [...this.notices.values()].find(n => !this.seenResolved.has(n.id) && n.kind === body.kind && n.path === body.path)
    const notice = { ...same, ...body, id: same?.id ?? randomUUID(), side: 'cloud', at: Date.now() }
    this.notices.set(notice.id, notice)
    await this.oss.putJson(this.layout.notice(notice.id), notice)
    return notice
  }

  // MARK: Events, from watching the bucket

  emit(type, data = {}) {
    this.seq += 1
    this.events.push({ seq: this.seq, workspaceId: this.config.driveId, type, at: Date.now(), ...data })
    if (this.events.length > 200) this.events.splice(0, this.events.length - 200)
  }

  async waitForEvents(after, waitMs) {
    const deadline = Date.now() + Math.min(waitMs, 25_000)
    while (true) {
      const events = this.events.filter(event => event.seq > after)
      if (events.length > 0 || Date.now() >= deadline || after >= 999999999) return { seq: this.seq, events }
      await this.poll().catch(error => this.log(`watch: ${error.message}`))
      if (this.events.some(event => event.seq > after)) continue
      await sleep(Math.max(0, Math.min(POLL_MS, deadline - Date.now())))
    }
  }

  /** One look at the bucket: new revisions from others, a newer sandbox, folders, answered notices. */
  async poll() {
    const before = this.head
    const newer = await this.oss.list(this.layout.revisions, before === 0 ? {} : { marker: this.layout.revision(before) })
    for (const { key } of newer) {
      const rev = numberOf(key)
      const revision = await this.readRevision(rev)
      this.head = Math.max(this.head, rev)
      this.emit('revision/new', { rev, holder: revision.holder })
    }
    if (this.newerGen === null) {
      const claims = await this.oss.list(this.layout.gens, { marker: this.layout.gen(this.gen), limit: 1 })
      if (claims.length > 0) {
        this.newerGen = numberOf(claims[0].key)
        this.emit('lease/changed', { holder: `gen-${this.newerGen}`, epoch: this.newerGen })
      }
    }
    const folders = await this.listFolders()
    if (JSON.stringify(folders) !== JSON.stringify(this.folderNames)) this.emit('drive/folders', { folders })
    this.folderNames = folders
    if (this.notices.size > 0) {
      for (const { key } of await this.oss.list(this.layout.notices)) {
        const id = /([^/]+)\.resolved\.json$/.exec(key)?.[1]
        if (id === undefined || this.seenResolved.has(id) || !this.notices.has(id)) continue
        this.seenResolved.add(id)
        const resolved = await this.oss.getJson(key)
        this.emit('notice/resolved', { notice: { ...this.notices.get(id), resolved } })
      }
    }
    await this.pollDevices()
  }

  async listFolders() {
    const names = (await this.oss.list(this.layout.folders)).map(({ key }) => decodeURIComponent(key.slice(this.layout.folders.length)))
    return names.filter(name => name !== '').sort()
  }

  /** Each device's SSH key lets it into this sandbox: a device added while it runs gets in too. */
  async pollDevices() {
    if (this.config.authorizedKeysFile === undefined || Date.now() - this.devicesAt < DEVICES_EVERY_MS) return
    this.devicesAt = Date.now()
    const lines = []
    for (const { key } of await this.oss.list(this.layout.devices)) {
      const device = await this.oss.getJson(key).catch(() => null)
      if (/^ssh-ed25519 [A-Za-z0-9+/=]+( [^\n]*)?$/.test(device?.publicKey ?? '')) lines.push(`no-agent-forwarding,no-X11-forwarding ${device.publicKey}\n`)
    }
    const keys = lines.sort().join('')
    if (keys === this.deviceKeys) return
    this.deviceKeys = keys
    writeFileSync(this.config.authorizedKeysFile, keys, { mode: 0o600 })
  }
}
