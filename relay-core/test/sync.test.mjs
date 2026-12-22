import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { createHash } from 'node:crypto'
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { after, before, beforeEach, test } from 'node:test'
import { zstdCompressSync, zstdDecompressSync } from 'node:zlib'
import { SoloControl, SoloLayout } from '../lib/solo.mjs'
import { OssBucket } from '../lib/oss.mjs'
import { SyncEngine, isExcluded, projectNameOf, scanFolder, scanSessions, sessionIdsOnDisk } from '../lib/sync.mjs'
import { fakeOss } from './fake-oss.mjs'

// The engine against a drive kept in OSS (a stand-in bucket), as a cloud sandbox runs it.
let dir, oss, endpoint, client, workspace, a, b, leaseA, layout, bucket

const session = (home, cwd, id, lines) => {
  const project = projectNameOf(cwd)
  const sessionDir = join(home, 'sessions', project, id)
  mkdirSync(sessionDir, { recursive: true })
  writeFileSync(join(sessionDir, 'session.lock'), '')
  writeFileSync(join(sessionDir, 'session.v4.jsonl.zstd'), zstdCompressSync(Buffer.from(lines.map(l => JSON.stringify(l)).join('\n') + '\n')))
  return sessionDir
}

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'relay-test-'))
  oss = fakeOss()
  endpoint = await oss.listen()
})
after(async () => { await oss.close(); rmSync(dir, { recursive: true, force: true }) })

/** A drive under its own prefix, its sandbox generation `gen` claimed. */
const drive = async (prefix, path, gen = 1) => {
  const credentials = () => ({ accessKeyId: 'AK', accessKeySecret: 'SK' })
  layout = new SoloLayout(prefix)
  bucket = new OssBucket({ bucket: 'test-bucket', region: 'cn-beijing', endpoint, credentials })
  await bucket.putJson(layout.gen(gen), { gen }, { create: true }).catch(() => {})
  return new SoloControl({ bucket: 'test-bucket', region: 'cn-beijing', prefix, driveId: 'd1', gen, path, endpoint, credentials: credentials() }, { log: () => {} })
}

beforeEach(async () => {
  const name = `w${Math.random().toString(36).slice(2)}`
  const rootA = join(dir, name, 'a')
  const rootB = join(dir, name, 'b')
  mkdirSync(rootA, { recursive: true })
  mkdirSync(rootB, { recursive: true })
  client = await drive(name, rootA)
  workspace = await client.json('POST', '/v1/workspaces', { path: rootA })
  a = new SyncEngine({ client, workspaceId: workspace.id, root: rootA, dshHome: join(dir, name, 'ha'), holderName: 'computer' })
  b = new SyncEngine({ client, workspaceId: workspace.id, root: rootB, dshHome: join(dir, name, 'hb'), holderName: 'cloud' })
  leaseA = await client.json('POST', `/v1/workspaces/${workspace.id}/lease/claim`, { holder: 'computer' })
})

const commitA = () => a.commit({ holder: 'computer', epoch: leaseA.epoch })

test('dot paths never sync, at any depth', async () => {
  assert.equal(isExcluded('.git/config'), true)
  assert.equal(isExcluded('src/.env'), true)
  assert.equal(isExcluded('src/app.js'), false)
  mkdirSync(join(a.root, '.git'))
  writeFileSync(join(a.root, '.git/config'), 'token')
  writeFileSync(join(a.root, '.env'), 'secret')
  writeFileSync(join(a.root, '报告.md'), 'hello')
  await commitA()
  await b.pull()
  assert.deepEqual(readdirSync(b.root), ['报告.md'])
  assert.equal(readFileSync(join(b.root, '报告.md'), 'utf8'), 'hello')
})

test('a symlink leaving the folder is not synced; one inside stays a link', () => {
  writeFileSync(join(a.root, 'x.txt'), 'x')
  symlinkSync('x.txt', join(a.root, 'inside'))
  symlinkSync('/etc/passwd', join(a.root, 'outside'))
  symlinkSync('../..', join(a.root, 'escape'))
  const { files } = scanFolder(a.root)
  assert.deepEqual(Object.keys(files).sort(), ['inside', 'x.txt'])
  assert.equal(files.inside.type, 'link')
})

test('both sides changing a file keeps the incoming version and a conflict copy', async () => {
  writeFileSync(join(a.root, 'doc.md'), 'base')
  await commitA()
  await b.pull()
  writeFileSync(join(a.root, 'doc.md'), 'from computer')
  await commitA()
  writeFileSync(join(b.root, 'doc.md'), 'from cloud')
  const { conflicts } = await b.pull()
  assert.equal(conflicts[0].kind, 'both-changed')
  assert.equal(readFileSync(join(b.root, 'doc.md'), 'utf8'), 'from computer')
  assert.equal(readFileSync(join(b.root, conflicts[0].copy), 'utf8'), 'from cloud')
})

test('same content on both sides is no conflict', async () => {
  writeFileSync(join(a.root, 'doc.md'), 'base')
  await commitA()
  await b.pull()
  writeFileSync(join(a.root, 'doc.md'), 'same')
  await commitA()
  writeFileSync(join(b.root, 'doc.md'), 'same')
  const { conflicts } = await b.pull()
  assert.deepEqual(conflicts, [])
})

test('delete against modify keeps the modified file', async () => {
  writeFileSync(join(a.root, 'doc.md'), 'base')
  writeFileSync(join(a.root, 'other.md'), 'other')
  await commitA()
  await b.pull()
  rmSync(join(a.root, 'doc.md'))
  await commitA()
  writeFileSync(join(b.root, 'doc.md'), 'edited')
  const { conflicts } = await b.pull()
  assert.equal(conflicts[0].kind, 'kept-modified')
  assert.equal(readFileSync(join(b.root, 'doc.md'), 'utf8'), 'edited')
})

test('a mass delete pauses and can be confirmed', async () => {
  for (let i = 0; i < 12; i++) writeFileSync(join(a.root, `f${i}.txt`), String(i))
  await commitA()
  await b.pull()
  for (let i = 0; i < 10; i++) rmSync(join(a.root, `f${i}.txt`))
  assert.equal(await commitA(), null)
  assert.equal(a.pausedDelete.count, 10)
  await a.commit({ holder: 'computer', epoch: leaseA.epoch, acceptMassDelete: true })
  const paused = await b.pull()
  assert.equal(paused.paused.count, 10)
  assert.equal(existsSync(join(b.root, 'f0.txt')), true)
  await b.pull({ acceptMassDelete: true })
  assert.equal(existsSync(join(b.root, 'f0.txt')), false)
})

test('a folder that suddenly looks empty is not committed until someone decides', async () => {
  for (let i = 0; i < 12; i++) writeFileSync(join(a.root, `f${i}.txt`), String(i))
  await commitA()
  for (let i = 0; i < 12; i++) rmSync(join(a.root, `f${i}.txt`))
  assert.equal(await commitA(), null)
  await a.keepFilesAgainstDelete()
  assert.equal(readFileSync(join(a.root, 'f3.txt'), 'utf8'), '3')
  assert.equal(await commitA(), null)
  assert.equal(a.pausedDelete, null)

  for (let i = 0; i < 12; i++) rmSync(join(a.root, `f${i}.txt`))
  assert.equal(await commitA(), null)
  await a.pull({ acceptMassDelete: true })
  const rev = await commitA()
  assert.notEqual(rev, null)
  assert.deepEqual((await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)).files, {})
})

test('saying no to an incoming delete keeps the files and sends them back', async () => {
  for (let i = 0; i < 12; i++) writeFileSync(join(a.root, `f${i}.txt`), String(i))
  await commitA()
  await b.pull()
  for (let i = 0; i < 10; i++) rmSync(join(a.root, `f${i}.txt`))
  await a.commit({ holder: 'computer', epoch: leaseA.epoch, acceptMassDelete: true })
  assert.equal((await b.pull()).paused.count, 10)
  await b.keepFilesAgainstDelete()
  const lease = await client.json('POST', `/v1/workspaces/${workspace.id}/lease/claim`, { holder: 'cloud', force: true })
  await b.commit({ holder: 'cloud', epoch: lease.epoch })
  await a.pull()
  assert.equal(readFileSync(join(a.root, 'f0.txt'), 'utf8'), '0')
})

test('a sandbox cannot commit once a newer one was started', async () => {
  writeFileSync(join(a.root, 'doc.md'), 'v1')
  await commitA()
  await bucket.putJson(layout.gen(2), { gen: 2 }, { create: true })
  writeFileSync(join(a.root, 'doc.md'), 'written after waking up')
  await assert.rejects(commitA(), error => error.code === 'lease/stale')
  const latest = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  assert.equal(latest.rev, 1)
})

test('a revision built on an old parent is refused', async () => {
  writeFileSync(join(a.root, 'doc.md'), 'v1')
  await commitA()
  const lease = await client.json('POST', `/v1/workspaces/${workspace.id}/lease/claim`, { holder: 'cloud', force: true })
  writeFileSync(join(b.root, 'b.txt'), 'b')
  await assert.rejects(b.commit({ holder: 'cloud', epoch: lease.epoch }), error => error.code === 'revision/behind')
})

test('session logs and referenced attachments travel in the revision; session.lock does not', async () => {
  const attachment = 'a'.repeat(64)
  const objectDir = join(a.dshHome, 'attachments/v1/objects/aa')
  mkdirSync(objectDir, { recursive: true })
  writeFileSync(join(objectDir, attachment), 'image bytes')
  const lines = [
    { cwd: a.root, id: 's1' },
    { seq: 1, time: 5, type: 'user/message', data: { content: [{ type: 'text', text: '写报告' }], image: attachment } },
    { seq: 2, time: 6, type: 'assistant/message', data: { message: { role: 'assistant', content: [{ type: 'text', text: '好的' }] } } },
  ]
  session(a.dshHome, a.root, 's1', lines)
  await commitA()

  const indexed = (await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)).sessions.s1
  assert.equal(indexed.title, '写报告')
  assert.equal(indexed.summary, '好的')

  b.dshHome = join(dir, 'hb-sessions', workspace.id)
  await b.pull()
  const project = readdirSync(join(b.dshHome, 'sessions'))[0]
  assert.deepEqual(readdirSync(join(b.dshHome, 'sessions', project, 's1')), ['session.v4.jsonl.zstd'])
  assert.equal(readFileSync(join(b.dshHome, 'attachments/v1/objects/aa', attachment), 'utf8'), 'image bytes')
})

test('a diverged session log is preserved rather than lost', async () => {
  const first = { cwd: a.root, id: 's1' }
  session(a.dshHome, a.root, 's1', [first, { seq: 1, type: 'x' }])
  await commitA()
  await b.pull()
  const project = readdirSync(join(a.dshHome, 'sessions'))[0]
  const local = join(b.dshHome, 'sessions', project, 's1', 'session.v4.jsonl.zstd')
  writeFileSync(local, zstdCompressSync(Buffer.from(`${JSON.stringify(first)}\n{"seq":1,"type":"from-cloud"}\n`)))
  session(a.dshHome, a.root, 's1', [first, { seq: 1, type: 'x' }, { seq: 2, type: 'y' }])
  await commitA()
  const { conflicts } = await b.pull()
  assert.equal(conflicts[0].kind, 'session-diverged')
  const branch = conflicts[0].copy
  assert.notEqual(branch, 's1')
  const log = zstdDecompressSync(readFileSync(join(b.dshHome, 'sessions', project, branch, 'session.v4.jsonl.zstd'))).toString().trim().split('\n').map(line => JSON.parse(line))
  assert.ok(log.some(event => event.type === 'from-cloud'))
  assert.ok(log.at(-1).data.title.endsWith('（云端的分支）'))
  assert.equal(log.at(-1).seq, 2)
  // The main line took the incoming version.
  assert.ok(zstdDecompressSync(readFileSync(local)).toString().includes('"type":"y"'))
})

test('a named title wins over the first message', async () => {
  session(a.dshHome, a.root, 's1', [
    { cwd: a.root },
    { seq: 1, type: 'user/message', data: { content: [{ type: 'text', text: '第一句' }] } },
    { seq: 2, type: 'session/title', data: { title: '渠道复盘' } },
  ])
  await commitA()
  assert.equal((await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)).sessions.s1.title, '渠道复盘')
})

/** Holds a session's flock the way dsh does, from another process. */
const holdLock = dir => new Promise(resolve => {
  const child = spawn('perl', ['-e', 'use Fcntl qw(:flock); $| = 1; open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die; print "ok\\n"; <STDIN>;', join(dir, 'session.lock')], { stdio: ['pipe', 'pipe', 'inherit'] })
  child.stdout.once('data', () => resolve(() => new Promise(done => { child.once('exit', done); child.stdin.end() })))
})

const logOf = dir => zstdDecompressSync(readFileSync(join(dir, 'session.v4.jsonl.zstd'))).toString()

test('a log dsh holds is not replaced, and is replaced once the lock is free', async () => {
  session(a.dshHome, a.root, 's1', [{ cwd: a.root }, { seq: 1, type: 'x' }])
  await commitA()
  await b.pull()
  const project = readdirSync(join(a.dshHome, 'sessions'))[0]
  const here = join(b.dshHome, 'sessions', project, 's1')
  const release = await holdLock(here)

  session(a.dshHome, a.root, 's1', [{ cwd: a.root }, { seq: 1, type: 'x' }, { seq: 2, type: 'y' }])
  await commitA()
  const held = await b.pull()
  assert.deepEqual(held.deferred, ['s1'])
  assert.equal(logOf(here).includes('"seq":2'), false)

  await release()
  const freed = await b.pull()
  assert.deepEqual(freed.deferred, [])
  assert.equal(logOf(here).includes('"seq":2'), true)
})

test('a person\'s edit arriving mid-turn leaves the holder\'s newer turns alone, before and after dsh lets go', async () => {
  // The holder (a) committed one turn and is running the next: its log is ahead of the revision.
  session(a.dshHome, a.root, 's1', [{ cwd: a.root }, { seq: 1, type: 'x' }])
  await commitA()
  const project = readdirSync(join(a.dshHome, 'sessions'))[0]
  const here = join(a.dshHome, 'sessions', project, 's1')
  session(a.dshHome, a.root, 's1', [{ cwd: a.root }, { seq: 1, type: 'x' }, { seq: 2, type: 'y' }])
  let release = await holdLock(here)
  try {
  // A device adds a file; the sessions in its revision are the holder's last committed ones.
  const latest = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  const sha = createHash('sha256').update('from the iPad').digest('hex')
  await client.putBlob(sha, Buffer.from('from the iPad'))
  await client.json('POST', `/v1/workspaces/${workspace.id}/revisions`, {
    parentRev: latest.rev, holder: 'device', contributor: true, files: { ...latest.files, 'ipad.md': { type: 'file', sha, size: 13, exec: false } },
  })
  const pulled = await a.pull()
  assert.deepEqual(pulled.deferred, [])
  assert.deepEqual(pulled.conflicts, [])
  assert.equal(readFileSync(join(a.root, 'ipad.md'), 'utf8'), 'from the iPad')

  // The turn ends: nothing is replaced, no branch appears, and the newer turn goes up.
  await release()
  release = null
  const again = await a.pull()
  assert.deepEqual(again.conflicts, [])
  assert.equal(logOf(here).includes('"seq":2'), true)
  assert.deepEqual(readdirSync(join(a.dshHome, 'sessions', project)), ['s1'])
  await commitA()
  const after = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  assert.ok(after.files['ipad.md'])
  assert.equal(after.sessions.s1.lastSeq, 2)
  } finally {
    await release?.()
  }
})

test('a commit keeps the newer entry for a session still waiting to be replaced', async () => {
  session(a.dshHome, a.root, 's1', [{ cwd: a.root }, { seq: 1, type: 'x' }])
  await commitA()
  await b.pull()
  const project = readdirSync(join(a.dshHome, 'sessions'))[0]
  const here = join(b.dshHome, 'sessions', project, 's1')
  const release = await holdLock(here)
  session(a.dshHome, a.root, 's1', [{ cwd: a.root }, { seq: 1, type: 'x' }, { seq: 2, type: 'y' }])
  await commitA()
  await b.pull()

  const lease = await client.json('POST', `/v1/workspaces/${workspace.id}/lease/claim`, { holder: 'cloud', force: true })
  writeFileSync(join(b.root, 'new.md'), 'new')
  await b.commit({ holder: 'cloud', epoch: lease.epoch })
  const latest = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  assert.equal(latest.sessions.s1.lastSeq, 2)
  await release()
})

test('a log being written does not stop the commit and keeps its last good copy', async () => {
  const dirA = session(a.dshHome, a.root, 's1', [{ cwd: a.root }, { seq: 1, type: 'x' }])
  writeFileSync(join(a.root, 'doc.md'), 'v1')
  await commitA()
  const good = (await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)).sessions.s1
  writeFileSync(join(dirA, 'session.v4.jsonl.zstd'), Buffer.from([1, 2, 3, 4]))
  writeFileSync(join(a.root, 'doc.md'), 'v2')
  await commitA()
  const latest = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  assert.deepEqual(latest.sessions.s1.files, good.files)
  assert.equal(a.sessionsPending, true)
  assert.notEqual(latest.files['doc.md'].sha, undefined)
})

test('work saved here survives a revision that did not touch the file', async () => {
  writeFileSync(join(a.root, 'doc.md'), 'base')
  writeFileSync(join(a.root, 'other.md'), 'base')
  await commitA()
  await b.pull()
  writeFileSync(join(a.root, 'other.md'), 'changed there')
  await commitA()
  writeFileSync(join(b.root, 'doc.md'), 'unsaved work')
  const { conflicts } = await b.pull()
  assert.deepEqual(conflicts, [])
  assert.equal(readFileSync(join(b.root, 'doc.md'), 'utf8'), 'unsaved work')
  assert.equal(readFileSync(join(b.root, 'other.md'), 'utf8'), 'changed there')
})

test('edits made while the daemon was off are not conflicts after a restart', async () => {
  writeFileSync(join(a.root, 'doc.md'), 'base')
  await commitA()
  await b.pull()
  writeFileSync(join(b.root, 'doc.md'), 'edited while off')
  const restarted = new SyncEngine({ client, workspaceId: workspace.id, root: b.root, dshHome: b.dshHome, holderName: 'cloud' })
  assert.equal(restarted.base.rev, b.base.rev)
  const { conflicts } = await restarted.pull()
  assert.deepEqual(conflicts, [])
  assert.equal(readFileSync(join(b.root, 'doc.md'), 'utf8'), 'edited while off')
})

test('a contributor leaves a file the Agent has locked for later', async () => {
  writeFileSync(join(a.root, 'doc.md'), 'base')
  await commitA()
  const before = (await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)).files['doc.md']
  await client.json('POST', `/v1/workspaces/${workspace.id}/lease/claim`, { holder: 'cloud', force: true })
  writeFileSync(join(a.root, 'doc.md'), 'editor saved around the read-only flag')
  writeFileSync(join(a.root, 'free.md'), 'free')
  await a.commit({ holder: 'computer', epoch: 0, contributor: true, lockedPaths: new Set(['doc.md']) })
  const latest = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  assert.deepEqual(latest.files['doc.md'], before)
  assert.notEqual(latest.files['free.md'], undefined)
})

test('a table listing the same files in another order is no change and no conflict', async () => {
  writeFileSync(join(a.root, 'a.md'), 'one')
  writeFileSync(join(a.root, 'b.md'), 'two')
  await commitA()
  // A device sends the same table back in its own order, keys and fields both, plus a new file.
  const latest = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  const flipped = entry => Object.fromEntries(Object.entries(entry).reverse())
  const files = Object.fromEntries(Object.entries(latest.files).reverse().map(([path, entry]) => [path, flipped(entry)]))
  const sha = createHash('sha256').update('three').digest('hex')
  await client.putBlob(sha, Buffer.from('three'))
  files['c.md'] = { exec: false, size: 5, sha, type: 'file' }
  await client.json('POST', `/v1/workspaces/${workspace.id}/revisions`, { parentRev: latest.rev, holder: 'device', contributor: true, files })
  // Meanwhile this side edited a file the device didn't touch.
  writeFileSync(join(a.root, 'a.md'), 'one, edited here')
  const pulled = await a.pull()
  assert.deepEqual(pulled.conflicts ?? [], [])
  assert.equal(readFileSync(join(a.root, 'a.md'), 'utf8'), 'one, edited here')
  assert.equal(readFileSync(join(a.root, 'c.md'), 'utf8'), 'three')
  // Only the edit goes up; without it there would be nothing to commit.
  const rev = await commitA()
  assert.equal(rev, latest.rev + 2)
  assert.equal(await commitA(), null)
})

test('project folders are named the way dsh names them', () => {
  assert.equal(projectNameOf('/home/u/my_data/ipad-v2/work/渠道复盘'), '--home-u-my_data-ipad-v2-work-~6E20~9053~590D~76D8--')
  assert.equal(projectNameOf('/Users/a b/c~d'), '--Users-a~0020b-c~007Ed--')
  assert.equal(projectNameOf('//x///y'), '--x-y--')
  assert.equal(projectNameOf('/'), '--root--')
  assert.equal(projectNameOf(`/${'a'.repeat(300)}`).length, 255)
})

test('a folder with a Chinese name finds its sessions, and a similarly named neighbor does not', async () => {
  const root = join(a.root, '渠道复盘')
  const home = join(a.dshHome, 'cn')
  session(home, root, 'session-own', [{ cwd: root }, { seq: 1, type: 'x' }])
  session(home, `${root}/子目录`, 'session-nested', [{ cwd: `${root}/子目录` }, { seq: 1, type: 'x' }])
  session(home, `${root}-旧`, 'session-other', [{ cwd: `${root}-旧` }, { seq: 1, type: 'x' }])
  assert.deepEqual(Object.keys(scanSessions(home, root)).sort(), ['session-nested', 'session-own'])
  assert.deepEqual(sessionIdsOnDisk(home, root).sort(), ['session-nested', 'session-own'])
})

test('a branch log keeps the header alone in its first frame, as dsh requires', async () => {
  const first = { type: 'session', cwd: a.root, id: 's1' }
  session(a.dshHome, a.root, 's1', [first, { seq: 1, type: 'x' }])
  await commitA()
  await b.pull()
  const project = readdirSync(join(a.dshHome, 'sessions'))[0]
  const local = join(b.dshHome, 'sessions', project, 's1', 'session.v4.jsonl.zstd')
  writeFileSync(local, zstdCompressSync(Buffer.from(`${JSON.stringify(first)}\n{"seq":1,"type":"from-cloud"}\n`)))
  session(a.dshHome, a.root, 's1', [first, { seq: 1, type: 'x' }, { seq: 2, type: 'y' }])
  await commitA()
  const { conflicts } = await b.pull()
  const raw = readFileSync(join(b.dshHome, 'sessions', project, conflicts[0].copy, 'session.v4.jsonl.zstd'))
  // A zstd frame's magic number marks each frame; the second one starts right after the header's.
  const magic = Buffer.from([0x28, 0xb5, 0x2f, 0xfd])
  const second = raw.indexOf(magic, 4)
  assert.ok(second > 0)
  const header = zstdDecompressSync(raw.subarray(0, second)).toString()
  assert.equal(header.indexOf('\n'), header.length - 1)
  assert.equal(JSON.parse(header).id, conflicts[0].copy)
})

test('a file lock excludes another Agent', async () => {
  const path = `/v1/workspaces/${workspace.id}/locks`
  await client.json('POST', path, { path: 'a.md', owner: 1, holder: 'computer', epoch: leaseA.epoch })
  await assert.rejects(client.json('POST', path, { path: 'a.md', owner: 2, holder: 'computer', epoch: leaseA.epoch }), error => error.code === 'lock/held')
  await client.json('POST', `${path}/release`, { holder: 'computer' })
  await client.json('POST', path, { path: 'a.md', owner: 2, holder: 'computer', epoch: leaseA.epoch })
})

test('a shared folder syncs one folder of the drive both ways and leaves the others alone', async () => {
  // b holds the whole drive (the cloud); share is the Mac's folder 项目, kept somewhere of its own.
  const shareRoot = join(dir, `share-${Math.random().toString(36).slice(2)}`)
  mkdirSync(shareRoot, { recursive: true })
  const share = new SyncEngine({ client, workspaceId: workspace.id, root: shareRoot, dshHome: join(shareRoot, '..', `${workspace.id}-sh`), holderName: 'computer', cover: { prefix: '项目' }, sessions: false, baseName: `${workspace.id}-项目` })
  const leaseB = await client.json('POST', `/v1/workspaces/${workspace.id}/lease/claim`, { holder: 'cloud', force: true })
  mkdirSync(join(b.root, '项目'), { recursive: true })
  mkdirSync(join(b.root, '周报'), { recursive: true })
  writeFileSync(join(b.root, '项目', '计划.md'), 'v1')
  writeFileSync(join(b.root, '周报', 'w1.md'), 'w1')
  await b.commit({ holder: 'cloud', epoch: leaseB.epoch })

  await share.pull()
  assert.deepEqual(readdirSync(shareRoot), ['计划.md'])
  // A person edits on the Mac; the commit keeps the other folder as it was.
  writeFileSync(join(shareRoot, '笔记.md'), 'mac')
  await share.commit({ holder: 'share:mac', epoch: 0, contributor: true })
  const revision = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  assert.deepEqual(Object.keys(revision.files).sort(), ['周报/w1.md', '项目/笔记.md', '项目/计划.md'])

  // The cloud changes both folders; only this one's change lands on the Mac.
  await b.pull()
  writeFileSync(join(b.root, '项目', '计划.md'), 'v2')
  writeFileSync(join(b.root, '周报', 'w2.md'), 'w2')
  await b.commit({ holder: 'cloud', epoch: leaseB.epoch })
  await share.pull()
  assert.equal(readFileSync(join(shareRoot, '计划.md'), 'utf8'), 'v2')
  assert.deepEqual(readdirSync(shareRoot).sort(), ['笔记.md', '计划.md'])
  // A commit based on an older drive is refused and goes through after a pull.
  writeFileSync(join(b.root, '周报', 'w3.md'), 'w3')
  await b.commit({ holder: 'cloud', epoch: leaseB.epoch })
  writeFileSync(join(shareRoot, '笔记.md'), 'mac 2')
  await assert.rejects(share.commit({ holder: 'share:mac', epoch: 0, contributor: true }), error => error.code === 'revision/behind')
  await share.pull()
  await share.commit({ holder: 'share:mac', epoch: 0, contributor: true })
  const after = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  assert.ok(after.files['周报/w3.md'] !== undefined)
  assert.equal((await client.getBlob(after.files['项目/笔记.md'].sha)).toString(), 'mac 2')
})

test('a folder kept by another engine is neither scanned nor written, and comes back after a pull', async () => {
  const leaseB = await client.json('POST', `/v1/workspaces/${workspace.id}/lease/claim`, { holder: 'cloud', force: true })
  for (const name of ['项目', '周报']) mkdirSync(join(b.root, name), { recursive: true })
  writeFileSync(join(b.root, '项目', '计划.md'), 'plan')
  writeFileSync(join(b.root, '周报', 'w1.md'), 'w1')
  await b.commit({ holder: 'cloud', epoch: leaseB.epoch })

  // The Mac's working copy of the drive: 项目 is a shared folder, linked in from elsewhere.
  const macRoot = join(dir, `mac-${Math.random().toString(36).slice(2)}`)
  const elsewhere = `${macRoot}-项目`
  mkdirSync(macRoot, { recursive: true })
  mkdirSync(elsewhere, { recursive: true })
  writeFileSync(join(elsewhere, '计划.md'), 'plan')
  symlinkSync(elsewhere, join(macRoot, '项目'))
  const mac = new SyncEngine({ client, workspaceId: workspace.id, root: macRoot, dshHome: `${macRoot}-home`, holderName: 'computer', cover: { except: ['项目'] } })
  await mac.pull()
  assert.equal(readFileSync(join(macRoot, '周报', 'w1.md'), 'utf8'), 'w1')
  const leaseMac = await client.json('POST', `/v1/workspaces/${workspace.id}/lease/claim`, { holder: 'mac', force: true })
  writeFileSync(join(macRoot, '周报', 'w2.md'), 'w2')
  await mac.commit({ holder: 'mac', epoch: leaseMac.epoch, includeSessions: false })
  const revision = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  assert.deepEqual(Object.keys(revision.files).sort(), ['周报/w1.md', '周报/w2.md', '项目/计划.md'])

  // The share stops: the folder becomes this engine's, and arrives before anything is committed.
  rmSync(join(macRoot, '项目'))
  mac.setCover({ except: [] })
  assert.equal(await mac.commit({ holder: 'mac', epoch: leaseMac.epoch, includeSessions: false }), null)
  await mac.pull()
  assert.equal(readFileSync(join(macRoot, '项目', '计划.md'), 'utf8'), 'plan')
  writeFileSync(join(macRoot, '周报', 'w3.md'), 'w3')
  await mac.commit({ holder: 'mac', epoch: leaseMac.epoch, includeSessions: false })
  const later = await client.json('GET', `/v1/workspaces/${workspace.id}/revisions/latest`)
  assert.deepEqual(Object.keys(later.files).sort(), ['周报/w1.md', '周报/w2.md', '周报/w3.md', '项目/计划.md'])
})

test('a session that moved to another project folder leaves its older copy aside, so dsh can start', async () => {
  // The Mac kept this task under its old folder; the drive brings it in under the drive's path.
  const old = session(a.dshHome, '/Users/a/旧文件夹', 'session-moved', [{ cwd: '/Users/a/旧文件夹', seq: 0 }])
  writeFileSync(join(b.root, 'x.md'), 'x')
  session(b.dshHome, b.root, 'session-moved', [{ cwd: b.root, seq: 0 }, { type: 'user/message', seq: 1, data: { content: [{ type: 'text', text: 'hi' }] } }])
  const leaseB = await client.json('POST', `/v1/workspaces/${workspace.id}/lease/claim`, { holder: 'cloud', force: true })
  await b.commit({ holder: 'cloud', epoch: leaseB.epoch })
  await a.pull()
  const projects = readdirSync(join(a.dshHome, 'sessions')).filter(project => existsSync(join(a.dshHome, 'sessions', project, 'session-moved')))
  assert.equal(projects.length, 1, `one copy only: ${projects}`)
  assert.ok(existsSync(join(a.dshHome, 'relay', 'superseded', old.split('/').at(-2), 'session-moved')))
})
