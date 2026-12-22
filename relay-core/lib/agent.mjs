// One folder on one side. It heartbeats the lease, syncs the folder and answers the dsh plugin.
// In the cloud it runs `dsh web` only while it holds the write right, and stopping dsh releases the
// log handles. On a computer the person's desktop app runs dsh, and `plugin` asks it to let go.
import { spawn } from 'node:child_process'
import { chmodSync, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, readlinkSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { userInfo } from 'node:os'
import { join, relative, sep } from 'node:path'
import { SyncEngine, sameValue, sessionIdsOnDisk, sha256 } from './sync.mjs'

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))
const HEARTBEAT_MS = Number(process.env.RELAY_HEARTBEAT_MS ?? 20_000)
const SYNC_MS = Number(process.env.RELAY_SYNC_MS ?? 2_000)
const WATCH_MS = Number(process.env.RELAY_WATCH_MS ?? 3_000)
const DSH_READY_MS = 90_000
const SYNC_FAILURES_BEFORE_NOTICE = 3
const HANDOFF_COMMIT_TRIES = 20
const HANDOFF_COMMIT_WAIT_MS = 250

export class RelayAgent {
  constructor(options) {
    // client (where the drive is kept: a SoloControl), root, title?, dshHome, side ('cloud' | 'computer'), holder? (how the lease names this side: the
    // host's device id; defaults to side), deviceId?, workspaceId? (take an existing folder into `root` as its home here),
    // dsh?: { bin, patch, port, env, cwd }, plugin?: { online, send }, embedded?, log,
    // mirror? (false: a Mac's working copy of the drive, synced only while the Agent works here; default true),
    // except? (folders of the drive another engine on this side keeps, linked into `root`)
    Object.assign(this, options)
    this.holder ??= this.side
    this.mirror ??= true
    this.except ??= []
    this.log ??= message => console.log(`[relay ${this.side}] ${message}`)
    this.lease = { holder: null, epoch: 0 }
    this.running = new Set()
    this.pending = new Map()
    this.draining = false
    this.handoff = null
    this.paused = false
    this.syncFailures = 0
    this.failureNotice = null
    this.reportedOversized = new Set()
    this.syncChain = Promise.resolve()
    this.stopping = false
    this.seq = 0
    this.web = null
    this.webToken = null
    this.readonly = new Set()
    this.watch = { approvals: new Map(), running: new Set() }
    this.stale = false
    // Files this side's Agent locked this turn; let go once the turn's writes are committed.
    this.locked = false
  }

  get holds() { return this.lease.holder === this.holder && !this.stale }

  /** Pulls and commits touch the same base revision, so they take turns. */
  serial(work) {
    const run = this.syncChain.then(work, work)
    this.syncChain = run.catch(() => {})
    return run
  }

  async start() {
    mkdirSync(this.root, { recursive: true })
    const workspace = await this.register()
    this.workspaceId = workspace.id
    // A host keeps the folder where it likes; the cloud knows it by the path it was shared from or made at.
    const cloudRoot = this.side === 'cloud' ? this.root : workspace.path
    this.engine = new SyncEngine({
      client: this.client, workspaceId: workspace.id, root: this.root, cloudRoot, dshHome: this.dshHome, holderName: this.side, scope: workspace.scope, log: this.log,
      cover: { except: this.except },
    })
    this.lease = workspace.lease
    this.remoteActivity = workspace.activity?.side === this.side ? null : workspace.activity ?? null
    this.seq = (await this.client.json('GET', '/v1/events?after=999999999')).seq
    // A working copy that isn't working stays as it was; it catches up when the Agent comes here.
    if (this.mirror || this.lease.holder === this.holder) {
      await this.report(await this.engine.pull())
      this.makeFolders(workspace.folders)
    }
    await this.claimIfFree()
    this.restoreReadonly()
    if (this.embedded !== true) {
      this.server = createServer((req, res) => this.handle(req, res).catch(error => {
        this.log(`plugin api error: ${error.message}`)
        res.writeHead(500)
        res.end('{}')
      }))
      await new Promise(resolve => this.server.listen(0, '127.0.0.1', resolve))
      this.apiUrl = `http://127.0.0.1:${this.server.address().port}`
      mkdirSync(join(this.dshHome, 'relay'), { recursive: true })
      writeFileSync(join(this.dshHome, 'relay', 'agent.json'), JSON.stringify({ api: this.apiUrl }), { mode: 0o600 })
    }
    if (this.holds === false && this.lease.holder === 'cloud') await this.plugin?.send({ type: 'remote', root: this.root }).catch(() => {})
    const tasks = [this.heartbeatLoop(), this.eventLoop(), this.syncLoop()]
    if (this.dsh !== undefined) tasks.push(this.watchLoop())
    this.tasks = tasks
    await this.reconcileWeb()
    // A handoff asked for while this process was down is still waiting.
    if (workspace.handoff?.status === 'requested' && this.holds) void this.drain(workspace.handoff).catch(error => this.log(`handoff: ${error.message}`))
    this.log(`ready: workspace ${workspace.id}, holder ${this.lease.holder}, epoch ${this.lease.epoch}`)
    return this
  }

  /** The folder as the control plane knows it: an existing one taken into this home, or one shared from here. */
  async register() {
    const title = this.title === undefined ? {} : { title: this.title }
    if (this.workspaceId !== undefined) {
      const workspace = await this.client.json('GET', `/v1/workspaces/${this.workspaceId}`)
      if (this.deviceId !== undefined && workspace.homes?.[this.deviceId] !== this.root) {
        return this.client.json('PUT', `/v1/workspaces/${this.workspaceId}/homes/${this.deviceId}`, { path: this.root })
      }
      return workspace
    }
    if (this.side === 'cloud') return this.client.json('POST', '/v1/workspaces', { path: this.root, ...title })
    return this.client.json('POST', '/v1/workspaces', { home: { path: this.root }, ...title })
  }

  async stop() {
    this.stopping = true
    await this.stopWeb()
    this.server?.close()
    this.server?.closeAllConnections()
  }

  async claimIfFree() {
    if (this.side === 'cloud' && this.lease.holder !== 'cloud') return
    // A folder that was left in the cloud stays there until someone takes it back, even if the sandbox is gone.
    if (this.side !== 'cloud' && this.lease.holder === 'cloud') return
    // Likewise one another host holds, offline or not: that host's, until a person moves it.
    if (this.side !== 'cloud' && this.lease.holder !== null && this.lease.holder !== this.holder) return
    // A working copy only takes the drive when a person moves the Agent here.
    if (!this.mirror && this.lease.holder !== this.holder) return
    try {
      this.lease = await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/lease/claim`, { holder: this.holder })
      this.stale = false
    } catch (error) {
      if (error.code !== 'lease/held') throw error
      this.lease = { holder: error.details.holder, epoch: error.details.epoch }
    }
  }

  // Everything the plugin asks. A failure on its side means "fail open": local work must not
  // stop because our service is down, and the next commit detects any conflict.
  async handle(req, res) {
    const url = new URL(req.url, this.apiUrl)
    const send = value => { res.writeHead(200, { 'content-type': 'application/json' }); res.end(JSON.stringify(value)) }
    const body = await new Promise(resolve => {
      let text = ''
      req.on('data', chunk => { text += chunk })
      req.on('end', () => resolve(text === '' ? {} : JSON.parse(text)))
    })
    const value = await this.pluginRoute(url.pathname, body)
    if (value !== undefined) return send(value)
    res.writeHead(404)
    res.end('{}')
  }

  /** What the dsh plugin asks. Undefined for a path it doesn't handle. */
  async pluginRoute(pathname, body) {
    if (pathname === '/allow') {
      if (!this.holds) return { allow: false, reason: `这个任务已在${this.side === 'computer' ? '云端' : '电脑上'}继续。` }
      if (this.draining) return { allow: false, reason: this.handoff?.park === true ? '云端正在休息，请稍后再发。' : '正在交接这个文件夹，请稍候。' }
      return { allow: true }
    }
    if (pathname === '/lock') return this.lockForAgent(body.path, body.owner)
    if (pathname === '/turn') {
      if (body.state === 'start') this.running.add(body.sessionId)
      else { this.running.delete(body.sessionId); this.commitSoon = true }
      await this.reportActivity()
      return { ok: true }
    }
    if (pathname === '/flushed') { this.commitSoon = true; return { ok: true } }
    if (pathname === '/pending') {
      const kinds = this.pending.get(body.sessionId) ?? new Set()
      if (body.state === 'on') kinds.add(body.kind)
      else kinds.delete(body.kind)
      if (kinds.size === 0) this.pending.delete(body.sessionId)
      else this.pending.set(body.sessionId, kinds)
      await this.reportActivity()
      return { ok: true }
    }
    // dsh's lock says whether a log is free, so there's nothing to track; a closed session just gets retried.
    if (pathname === '/session') {
      if (body.state === 'closed' && this.engine.deferredSessions.has(body.sessionId)) await this.serial(() => this.engine.pull())
      return { ok: true }
    }
    if (pathname === '/status') return this.status()
    return undefined
  }

  status() {
    return {
      side: this.side, path: this.root, title: this.title, workspaceId: this.workspaceId, lease: this.lease, holds: this.holds,
      rev: this.engine?.base.rev ?? 0, paused: this.paused, draining: this.draining, running: [...this.running],
      web: this.webUrl ?? null, conflicts: this.engine?.conflicts ?? [], pausedDelete: this.engine?.pausedDelete ?? null,
      deferred: [...this.engine?.deferredSessions ?? []], sessionIds: Object.keys(this.engine?.base.sessions ?? {}),
      progress: this.engine?.progress ?? null,
    }
  }

  async reportActivity() {
    const pending = Object.fromEntries([...this.pending].map(([id, kinds]) => [id, [...kinds]]))
    await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/activity`, { side: this.side, running: [...this.running], pending })
      .catch(error => this.log(`activity: ${error.message}`))
  }

  /** Tell the person what a pull or a commit couldn't settle by itself. */
  async report(result) {
    const notice = body => this.client.json('POST', `/v1/workspaces/${this.workspaceId}/notices`, { side: this.side, ...body })
    for (const conflict of result?.conflicts ?? []) await notice({ kind: conflict.kind, path: conflict.path, copy: conflict.copy })
    const paused = result?.paused ?? this.engine.pausedDelete
    if (paused !== null && paused !== undefined) await notice({ kind: 'mass-delete', count: paused.count, total: paused.total })
    // Without the plugin, a log the desktop app holds can only be replaced after it restarts.
    const held = this.engine.deferredSessions.size > 0
    if (held && this.heldNotice === undefined) this.heldNotice = await notice({ kind: 'restart-desktop' })
    if (!held && this.heldNotice !== undefined) {
      await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/notices/${this.heldNotice.id}/resolve`, { action: 'dismiss' })
      this.heldNotice = undefined
    }
    for (const path of this.engine.oversized ?? []) {
      if (this.reportedOversized.has(path)) continue
      this.reportedOversized.add(path)
      await notice({ kind: 'oversized', path })
    }
  }

  async syncFailed(error) {
    this.syncFailures += 1
    this.log(`sync: ${error.message}`)
    if (this.syncFailures < SYNC_FAILURES_BEFORE_NOTICE || this.failureNotice !== null) return
    const kind = error.code === 'ENOSPC' ? 'no-space' : 'sync-failed'
    this.failureNotice = await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/notices`, { kind, side: this.side, message: String(error.message).slice(0, 200) }).catch(() => null)
  }

  async syncRecovered() {
    this.syncFailures = 0
    if (this.failureNotice === null) return
    await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/notices/${this.failureNotice.id}/resolve`, { action: 'dismiss' }).catch(() => {})
    this.failureNotice = null
  }

  /** First write in a turn. The lock request doubles as the version check against the last revision. */
  async lockForAgent(path, owner) {
    if (!this.holds) return { ok: false, message: '这个工作区已交接到另一端，不能写入。' }
    const rel = path.startsWith(this.root + sep) ? relative(this.root, path).split(sep).join('/').normalize('NFC') : null
    if (rel === null || this.engine.filter.skip(rel)) return { ok: true }
    try {
      await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/locks`, { path: rel, owner, holder: this.holder, epoch: this.lease.epoch })
      this.locked = true
    } catch (error) {
      if (error.code === 'lease/stale') { this.onStale(error); return { ok: false, message: '写入权已转移，不能写入。' } }
      if (error.code === 'lock/held') return { ok: false, message: `文件 ${rel} 正被占用，请稍后再试。` }
      return { ok: true, unprotected: true }
    }
    return { ok: true }
  }

  onStale(error) {
    if (!this.holds) return
    this.stale = true
    this.lease = { holder: error.details?.holder ?? null, epoch: error.details?.epoch ?? this.lease.epoch }
    this.log(`lease lost to ${this.lease.holder}, stopping writes`)
    this.reconcileWeb()
    // Woke up to find someone else working here. Let go first, or the incoming log can't be applied.
    void this.plugin?.send({ type: 'release', root: this.root, mode: 'interrupt' }, { timeoutMs: 0 })
      .then(() => this.serial(() => this.engine.pull()))
      .then(result => this.report(result))
      .then(() => this.announceSessions())
      .then(() => this.plugin?.send({ type: 'updated', root: this.root }))
      .catch(pluginError => this.log(`after losing the lease: ${pluginError.message}`))
  }

  async heartbeatLoop() {
    while (!this.stopping) {
      await sleep(HEARTBEAT_MS)
      if (!this.holds) continue
      try {
        this.lease = await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/lease/heartbeat`, { holder: this.holder, epoch: this.lease.epoch })
      } catch (error) {
        if (error.code === 'lease/stale') this.onStale(error)
        else this.log(`heartbeat failed: ${error.message}`)
      }
    }
  }

  async eventLoop() {
    while (!this.stopping) {
      try {
        const { seq, events } = await this.client.json('GET', `/v1/events?after=${this.seq}&waitMs=20000`)
        this.seq = seq
        for (const event of events) if (event.workspaceId === this.workspaceId) await this.onEvent(event)
      } catch (error) {
        if (!this.stopping) { this.log(`event stream: ${error.message}`); await sleep(1000) }
      }
    }
  }

  async onEvent(event) {
    if (event.type === 'revision/new' && event.holder !== this.holder && (this.mirror || this.holds)) {
      const before = this.engine.base.sessions
      await this.report(await this.serial(() => this.engine.pull()))
      if (this.plugin !== undefined && !this.holds && !sameValue(this.engine.base.sessions, before)) {
        await this.announceSessions()
        await this.plugin.send({ type: 'updated', root: this.root }).catch(() => {})
      }
    }
    if (event.type === 'drive/folders' && (this.mirror || this.holds)) this.makeFolders(event.folders)
    if (event.type === 'lease/changed') await this.onLeaseChanged(event)
    if (event.type === 'handoff/requested' && this.holds) void this.drain(event.handoff).catch(error => this.log(`handoff: ${error.message}`))
    if (event.type === 'lock/acquired' && event.holder !== this.holder) this.setReadonly(event.path, true)
    if (event.type === 'lock/released' && event.holder !== this.holder) this.releaseReadonly()
    if (event.type === 'lease/changed') this.releaseReadonly()
    if (event.type === 'scope/changed') this.engine.setScope(event.scope)
    if (event.type === 'activity' && event.activity.side !== this.side) this.remoteActivity = event.activity
    if (event.type === 'notice/resolved' && event.notice.side === this.side && event.notice.kind === 'mass-delete') await this.settleMassDelete(event.notice.resolved.action)
    if (event.type === 'folder/deleted') {
      this.stopping = true
      this.log('the cloud copy of this folder was deleted')
    }
  }

  async onLeaseChanged(event) {
    const held = this.lease.holder === this.holder
    this.lease = { holder: event.holder, epoch: event.epoch }
    this.stale = false
    if (event.holder === this.holder) {
      await this.report(await this.serial(() => this.engine.pull()))
      this.makeFolders((await this.client.json('GET', `/v1/workspaces/${this.workspaceId}`).catch(() => ({}))).folders)
      await this.reportActivity()
      if (this.plugin !== undefined) {
        await this.announceSessions()
        await this.plugin.send({ type: 'reclaim', root: this.root }).catch(error => this.log(`reclaim: ${error.message}`))
      }
    } else if (held && !this.draining) {
      // Taken over while this side was away; the commit that would have raced it is refused by epoch.
      await this.plugin?.send({ type: 'release', root: this.root, mode: 'interrupt' }).catch(() => {})
    } else if (event.holder === 'cloud') {
      await this.plugin?.send({ type: 'remote', root: this.root }).catch(() => {})
    }
    await this.reconcileWeb()
  }

  /** Sessions that arrived from elsewhere belong in the desktop app's sidebar under this folder. */
  async announceSessions() {
    if (this.plugin === undefined) return
    // On disk, not just in the revision: a branch stays local until this side can commit sessions again.
    await this.plugin.send({ type: 'folder', root: this.root, title: this.title, sessionIds: sessionIdsOnDisk(this.dshHome, this.root) })
      .catch(error => this.log(`folder: ${error.message}`))
  }

  async settleMassDelete(action) {
    if (action === 'continue') await this.report(await this.serial(() => this.engine.pull({ acceptMassDelete: true })))
    else await this.serial(() => this.engine.keepFilesAgainstDelete())
    this.commitSoon = true
  }

  /** Stop taking input, finish or interrupt the turn, commit, and give the write right away. */
  async drain(handoff) {
    // Asked to rest, but a turn or a question came in meanwhile: the cloud stays up.
    if (handoff.park === true && !this.draining && (this.running.size > 0 || this.pending.size > 0)) {
      this.log('staying up: a turn is running')
      await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/handoff/${handoff.id}/decline`, { holder: this.holder, epoch: this.lease.epoch })
        .catch(error => this.log(`decline: ${error.message}`))
      return
    }
    if (this.draining) {
      // Someone chose not to wait after all.
      const interrupting = handoff.mode === 'interrupt' && this.handoff?.mode !== 'interrupt'
      this.handoff = handoff
      if (interrupting) await this.plugin?.send({ type: 'interrupt', root: this.root }).catch(() => {})
      return
    }
    this.draining = true
    this.handoff = handoff
    try {
      await this.stopWork()
      this.running.clear()
      this.pending.clear()
      await this.reportActivity()
      await this.serial(() => this.commitForHandoff())
      await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/handoff/${this.handoff.id}/ready`, { holder: this.holder, epoch: this.lease.epoch })
      this.log(this.handoff.park === true ? 'committed; the cloud can rest' : `handed off to ${this.handoff.to}`)
    } finally {
      this.draining = false
      this.handoff = null
    }
  }

  /** The last commit before letting go. A person's edit may have landed first, and a log may still be settling. */
  async commitForHandoff() {
    const commit = () => this.engine.commit({ holder: this.holder, epoch: this.lease.epoch, acceptMassDelete: true })
    for (let attempt = 0; ; attempt += 1) {
      try {
        await commit()
        if (!this.engine.sessionsPending) return
      } catch (error) {
        if (error.code === 'revision/behind') await this.engine.pull()
        else if (error.code !== 'file/changed') throw error
      }
      if (attempt >= HANDOFF_COMMIT_TRIES) {
        await commit()
        return
      }
      await sleep(HANDOFF_COMMIT_WAIT_MS)
    }
  }

  async stopWork() {
    if (this.plugin?.online() === true) {
      await this.plugin.send({ type: 'release', root: this.root, mode: this.handoff.mode }, { timeoutMs: 0 })
      return
    }
    if (this.dsh === undefined) {
      // The desktop app isn't listening: nothing can stop it from here. Its writes after this point
      // lose to the new holder and come back as a branch when it restarts.
      this.log('handing off without the desktop plugin')
      return
    }
    while (this.handoff.mode === 'wait' && this.running.size > 0 && !this.stopping) await sleep(300)
    await this.stopWeb()
  }

  async syncLoop() {
    while (!this.stopping) {
      await sleep(SYNC_MS)
      if (this.paused || this.draining) continue
      await this.serial(() => this.syncOnce())
    }
  }

  async syncOnce() {
    if (this.paused || this.draining) return
    const includeSessions = this.commitSoon === true || this.engine.sessionsPending
    try {
      if (this.engine.deferredSessions.size > 0) await this.engine.pull()
      if (this.holds) {
        this.commitSoon = false
        await this.engine.commit({ holder: this.holder, epoch: this.lease.epoch, includeSessions })
        // The turn is over and what it wrote is in: a person can change those files again.
        if (this.locked && this.running.size === 0) await this.releaseLocks()
      } else if (this.side !== 'cloud' && !this.holds && this.mirror) {
        // A person can keep editing on the computer. Files the Agent has locked wait their turn.
        await this.engine.commit({ holder: this.holder, epoch: this.lease.epoch, contributor: true, lockedPaths: this.readonly })
      }
      await this.report()
      await this.syncRecovered()
    } catch (error) {
      if (includeSessions) this.commitSoon = true
      if (error.code === 'lease/stale') this.onStale(error)
      else if (error.code === 'revision/behind') await this.engine.pull().then(result => this.report(result)).catch(pullError => this.syncFailed(pullError))
      else if (error.code !== 'file/changed') await this.syncFailed(error)
    }
  }

  /** The drive's empty folders exist where the Agent works, so it sees them before they hold files. */
  makeFolders(folders) {
    for (const name of folders ?? []) {
      if (typeof name !== 'string' || name === '' || name.includes('/') || name.startsWith('.') || this.except.includes(name)) continue
      mkdirSync(join(this.root, name), { recursive: true })
    }
  }

  async releaseLocks() {
    this.locked = false
    await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/locks/release`, { holder: this.holder })
      .catch(error => { this.locked = true; this.log(`release locks: ${error.message}`) })
  }

  // Files the other side's Agent has locked turn read-only here, so a person sees it right away.
  setReadonly(rel, on) {
    const full = join(this.root, rel)
    if (!existsSync(full)) return
    const mode = statSync(full).mode & 0o777
    chmodSync(full, on ? mode & ~0o222 : mode | 0o200)
    if (on) this.readonly.add(rel)
    else this.readonly.delete(rel)
    this.saveReadonly()
  }

  releaseReadonly() { for (const rel of [...this.readonly]) this.setReadonly(rel, false) }

  get readonlyFile() { return join(this.dshHome, 'relay', `readonly-${this.workspaceId}-${this.side}.json`) }
  saveReadonly() {
    mkdirSync(join(this.dshHome, 'relay'), { recursive: true })
    writeFileSync(this.readonlyFile, JSON.stringify([...this.readonly]))
  }

  /** A crash must not leave the user's files locked. */
  restoreReadonly() {
    if (!existsSync(this.readonlyFile)) return
    this.readonly = new Set(JSON.parse(readFileSync(this.readonlyFile, 'utf8')))
    this.releaseReadonly()
  }

  async reconcileWeb() {
    if (this.dsh === undefined || this.stopping) return
    if (this.holds && !this.draining) await this.startWeb()
    else await this.stopWeb()
  }

  async startWeb() {
    if (this.web !== null) return
    const { bin, patch, port, env = {} } = this.dsh
    const args = ['--profile', 'web', '--patch', patch, '--host', '127.0.0.1', '--port', String(port), '--no-open']
    const child = spawn(bin, args, {
      cwd: this.root,
      env: { ...process.env, ...env, DSH_HOME: this.dshHome, RELAY_AGENT_URL: this.apiUrl },
      stdio: ['ignore', 'pipe', 'pipe'],
    })
    this.web = child
    let output = ''
    child.stdout.on('data', chunk => { output += chunk })
    child.stderr.on('data', chunk => this.log(`dsh: ${String(chunk).trim().slice(0, 300)}`))
    child.on('exit', code => {
      if (this.web === child) this.web = null
      this.log(`dsh web exited (${code})`)
    })
    const deadline = Date.now() + DSH_READY_MS
    while (Date.now() < deadline && this.web === child) {
      const match = new RegExp(`http://127\\.0\\.0\\.1:${port}[^\\s]*token=([^\\s&]+)`).exec(output)
      if (match !== null) {
        this.webToken = decodeURIComponent(match[1])
        this.webUrl = `http://127.0.0.1:${port}`
        await this.announceWeb()
        return
      }
      await sleep(200)
    }
    throw new Error(`dsh web did not start: ${output.slice(0, 300)}`)
  }

  async announceWeb() {
    this.log(`dsh web ready at ${this.webUrl}`)
    // The computer's browser and local clients open dsh with this; it stays private to the user.
    writeFileSync(join(this.dshHome, 'relay', 'web.json'), JSON.stringify({ url: this.webUrl, token: this.webToken }), { mode: 0o600 })
    if (this.side !== 'cloud') return
    await this.client.json('POST', `/v1/workspaces/${this.workspaceId}/sandbox/ready`, {
      sshPort: this.dsh.sshPort, webPort: this.dsh.port, webToken: this.webToken,
      sshUser: userInfo().username,
      hostKey: readFileSync(this.dsh.hostKeyFile, 'utf8').trim().split(' ').slice(0, 2).join(' '),
    })
  }

  async stopWeb() {
    const child = this.web
    if (child === null) return
    this.web = null
    this.webUrl = undefined
    this.webToken = null
    this.cookie = undefined
    const exited = new Promise(resolve => child.once('exit', resolve))
    child.kill('SIGTERM')
    const timer = setTimeout(() => child.kill('SIGKILL'), 8000)
    await exited
    clearTimeout(timer)
    this.watch = { approvals: new Map(), running: new Set() }
  }

  /** Watches `dsh web` so a push can go out while no App is connected. */
  async watchLoop() {
    while (!this.stopping) {
      await sleep(WATCH_MS)
      if (this.side !== 'cloud' || this.webUrl === undefined) continue
      try { await this.watchOnce() } catch (error) { this.cookie = undefined; this.log(`watch: ${error.message}`) }
    }
  }

  async webCall(endpoint, args) {
    if (this.cookie === undefined) {
      const response = await fetch(`${this.webUrl}/connect?token=${encodeURIComponent(this.webToken)}&interactions=none`, { redirect: 'manual' })
      this.cookie = response.headers.getSetCookie().map(cookie => cookie.split(';')[0]).join('; ')
    }
    const response = await fetch(`${this.webUrl}/api/${endpoint}`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', cookie: this.cookie },
      body: JSON.stringify({ type: 'client-request', rpcId: sha256(`${Date.now()}${Math.random()}`).slice(0, 24), method: endpoint, payload: { args } }),
    })
    const reply = await response.json()
    if (reply.result?.ok !== true) throw new Error(`${endpoint}: ${JSON.stringify(reply.result?.error ?? reply).slice(0, 200)}`)
    return reply.result.value
  }

  async watchOnce() {
    const { items } = await this.webCall('session/list', { _request: {} })
    for (const item of items) {
      const id = item.sessionId
      if (item.running !== true) {
        if (this.watch.running.delete(id)) await this.notify('turn/finished', id)
        this.watch.approvals.delete(id)
        this.running.delete(id)
        this.pending.delete(id)
        continue
      }
      this.watch.running.add(id)
      this.running.add(id)
      const state = await this.webCall('session/state', { request: { sessionId: id } })
      const pending = (state.pendingInput ?? []).join(',')
      if (pending === '') this.pending.delete(id)
      else this.pending.set(id, new Set(state.pendingInput))
      if (pending !== '' && this.watch.approvals.get(id) !== pending) {
        this.watch.approvals.set(id, pending)
        await this.notify('approval/pending', id, state.pendingInput)
      } else if (pending === '') this.watch.approvals.delete(id)
    }
    await this.reportActivity()
  }

  notify(type, sessionId, kinds) {
    return this.client.json('POST', `/v1/workspaces/${this.workspaceId}/notify`, { type, sessionId, kinds })
  }
}
