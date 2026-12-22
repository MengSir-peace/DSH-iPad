// A cloud agent with no control plane: it keeps the drive in OSS itself, and devices write there too.
import assert from 'node:assert/strict'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { after, before, test } from 'node:test'
import { zstdCompressSync } from 'node:zlib'
import { fakeOss } from './fake-oss.mjs'

process.env.RELAY_SYNC_MS = '150'
process.env.RELAY_HEARTBEAT_MS = '200'
process.env.RELAY_SOLO_POLL_MS = '100'
process.env.RELAY_SOLO_DEVICES_MS = '0'
const { RelayAgent } = await import('../lib/agent.mjs')
const { SoloControl, SoloLayout, pad } = await import('../lib/solo.mjs')
const { OssBucket } = await import('../lib/oss.mjs')
const { sha256 } = await import('../lib/sync.mjs')

let dir, oss, endpoint
const agents = []
const credentials = { accessKeyId: 'AK', accessKeySecret: 'SK', securityToken: 'STS' }

before(async () => {
  dir = mkdtempSync(join(tmpdir(), 'relay-solo-'))
  oss = fakeOss({ securityToken: 'STS' })
  endpoint = await oss.listen()
})
after(async () => {
  for (const agent of agents) await agent.stop()
  await oss.close()
  rmSync(dir, { recursive: true, force: true })
})

const until = async (check, what) => {
  for (let i = 0; i < 150; i += 1) {
    if (await check()) return
    await new Promise(resolve => setTimeout(resolve, 50))
  }
  assert.fail(`timed out waiting for ${what}`)
}

/** What a device does: writes straight to the bucket, as the App will. */
const device = prefix => ({
  layout: new SoloLayout(prefix),
  bucket: new OssBucket({ bucket: 'test-bucket', region: 'cn-beijing', endpoint, credentials: () => credentials }),
})

/** A drive with a claimed sandbox generation, and the agent that sandbox runs. */
async function cloudAgent(prefix, { gen = 1 } = {}) {
  const { layout, bucket } = device(prefix)
  await bucket.putJson(layout.gen(gen), { gen, device: 'ipad', at: Date.now() }, { create: true })
  const root = join(dir, prefix, '云盘')
  mkdirSync(root, { recursive: true })
  const credentialsFile = join(dir, `${prefix}-oss.json`)
  writeFileSync(credentialsFile, JSON.stringify(credentials))
  const authorizedKeysFile = join(dir, `${prefix}-keys`)
  const client = new SoloControl({ bucket: 'test-bucket', region: 'cn-beijing', prefix, driveId: 'd1', gen, path: root, endpoint, credentialsFile, authorizedKeysFile }, { log: () => {} })
  const agent = new RelayAgent({ client, root, dshHome: join(dir, `${prefix}-home`), side: 'cloud', embedded: true, log: () => {} })
  agents.push(agent)
  await agent.start()
  return { agent, client, root, layout, bucket, authorizedKeysFile }
}

test('the agent commits to the bucket, and a device reads what it wrote', async () => {
  const { root, layout, bucket } = await cloudAgent('a')
  writeFileSync(join(root, '报告.md'), '季度报告')
  await until(async () => existsSync(join(dir, 'never')) || (await bucket.list(layout.revisions)).length > 0, 'a revision')
  const revision = await bucket.getJson(layout.revision(1))
  assert.equal(revision.parentRev, 0)
  assert.equal(revision.holder, 'cloud')
  assert.equal(revision.epoch, 1)
  const entry = revision.files['报告.md']
  assert.equal((await bucket.get(layout.blob(entry.sha))).toString(), '季度报告')
  assert.equal((await bucket.getJson(layout.head)).rev, 1)
  // Everything went through signed requests with the temporary token.
  assert.ok(oss.requests.length > 0)
})

test('a device\'s edit lands as the next revision and the agent brings it in', async () => {
  const { agent, root, layout, bucket } = await cloudAgent('b')
  writeFileSync(join(root, 'notes.md'), 'first')
  await until(async () => agent.engine.base.rev === 1, 'the first commit')
  const data = Buffer.from('from the iPad')
  const sha = sha256(data)
  await bucket.put(layout.blob(sha), data)
  const latest = await bucket.getJson(layout.revision(1))
  await bucket.putJson(layout.revision(2), {
    rev: 2, parentRev: 1, holder: 'device', epoch: 1, createdAt: Date.now(),
    files: { ...latest.files, 'ipad.md': { type: 'file', sha, size: data.length, exec: false } }, sessions: latest.sessions, attachments: latest.attachments,
  }, { create: true })
  await until(() => existsSync(join(root, 'ipad.md')), 'the device\'s file in the sandbox')
  assert.equal(readFileSync(join(root, 'ipad.md'), 'utf8'), 'from the iPad')
  // The same revision again is refused: the first writer of a number is the only one.
  await assert.rejects(bucket.putJson(layout.revision(2), {}, { create: true }), { code: 'object/exists' })
})

test('two writers racing for one revision: the loser is told it is behind', async () => {
  const { client, layout, bucket } = await cloudAgent('c')
  await until(async () => (await client.findHead()) >= 0, 'start')
  await bucket.putJson(layout.revision(1), { rev: 1, parentRev: 0, holder: 'device', files: {}, sessions: {}, attachments: [] }, { create: true })
  await assert.rejects(client.json('POST', '/v1/workspaces/d1/revisions', { parentRev: 0, holder: 'cloud', epoch: 1, files: {}, sessions: {} }), { code: 'revision/behind' })
})

test('a newer sandbox fences this one off: it stops writing', async () => {
  const { agent, client, root, layout, bucket } = await cloudAgent('d')
  writeFileSync(join(root, 'a.md'), 'a')
  await until(async () => agent.engine.base.rev === 1, 'the first commit')
  await bucket.putJson(layout.gen(2), { gen: 2 }, { create: true })
  await until(() => agent.holds === false, 'the agent to see the newer sandbox')
  await assert.rejects(client.json('POST', '/v1/workspaces/d1/revisions', { parentRev: 1, holder: 'cloud', epoch: 1, files: {}, sessions: {} }), { code: 'lease/stale' })
  writeFileSync(join(root, 'late.md'), 'too late')
  await new Promise(resolve => setTimeout(resolve, 600))
  assert.equal((await bucket.list(layout.revisions)).length, 1)
})

test('locks, turns and waiting questions go up as the sandbox\'s activity', async () => {
  const { agent, layout, bucket } = await cloudAgent('e')
  agent.running.add('s1')
  agent.pending.set('s1', new Set(['approval']))
  await agent.reportActivity()
  assert.deepEqual(await agent.lockForAgent(join(agent.root, 'x.md'), 'turn-1'), { ok: true })
  const activity = await bucket.getJson(`${layout.cloud(1)}activity.json`)
  assert.deepEqual(activity.running, ['s1'])
  assert.deepEqual(activity.pending, { s1: ['approval'] })
  assert.deepEqual(activity.locks, { 'x.md': 'turn-1' })
  assert.equal((await agent.lockForAgent(join(agent.root, 'x.md'), 'turn-2')).ok, false)
})

test('a compressed session log also goes up as plain text for devices', async () => {
  const { client, layout, bucket } = await cloudAgent('f')
  const plain = '{"seq":1,"type":"user/message"}\n'
  const packed = zstdCompressSync(Buffer.from(plain))
  const sha = sha256(packed)
  await client.putBlob(sha, packed)
  await client.json('POST', '/v1/workspaces/d1/revisions', {
    parentRev: await client.findHead(), holder: 'cloud', epoch: 1, files: {},
    sessions: { s1: { project: 'p', log: 'session.v4.jsonl.zstd', lastSeq: 1, files: { 'session.v4.jsonl.zstd': { sha, size: packed.length } } } },
  })
  assert.equal((await bucket.get(layout.plainLog(sha))).toString(), plain)
})

test('notices go up, and a person\'s answer comes back as an event', async () => {
  const { client, layout, bucket } = await cloudAgent('g')
  const notice = await client.json('POST', '/v1/workspaces/d1/notices', { kind: 'mass-delete', count: 3, total: 4 })
  assert.equal((await bucket.getJson(layout.notice(notice.id))).kind, 'mass-delete')
  const { seq } = await client.json('GET', '/v1/events?after=999999999')
  await bucket.putJson(layout.resolved(notice.id), { action: 'continue', at: Date.now() })
  const { events } = await client.json('GET', `/v1/events?after=${seq}&waitMs=3000`)
  const resolved = events.find(event => event.type === 'notice/resolved')
  assert.equal(resolved.notice.resolved.action, 'continue')
  assert.equal(resolved.notice.side, 'cloud')
})

test('empty folders made on a device appear in the sandbox', async () => {
  const { root, layout, bucket } = await cloudAgent('h')
  await bucket.put(layout.folder('新文件夹'), Buffer.alloc(0))
  await until(() => existsSync(join(root, '新文件夹')), 'the folder')
})

test('a device registered while the sandbox runs gets its key in', async () => {
  const { layout, bucket, authorizedKeysFile, agent } = await cloudAgent('i')
  const key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl ipad'
  await bucket.putJson(`${new SoloLayout('i').devices}dev-1.json`, { name: 'iPad', kind: 'device', publicKey: key })
  await until(() => existsSync(authorizedKeysFile) && readFileSync(authorizedKeysFile, 'utf8').includes(key), 'the key')
  assert.ok(agent.holds)
  assert.equal(layout.revision(12), `i/drive/revisions/${pad(12)}.json`)
})

test('the Agent\'s file locks go once its turn is over and committed', async () => {
  const { agent, layout, bucket } = await cloudAgent('j')
  agent.running.add('s1')
  assert.equal((await agent.lockForAgent(join(agent.root, 'notes.md'), 1)).ok, true)
  writeFileSync(join(agent.root, 'notes.md'), 'written by the Agent')
  const locks = async () => Object.keys((await bucket.getJson(`${layout.cloud(1)}activity.json`)).locks)
  assert.deepEqual(await locks(), ['notes.md'])
  // Mid-turn the lock stays, commits or not.
  await agent.serial(() => agent.syncOnce())
  assert.deepEqual(await locks(), ['notes.md'])
  // The turn ends; the next pass commits its writes, then lets go.
  agent.running.delete('s1')
  agent.commitSoon = true
  await agent.serial(() => agent.syncOnce())
  assert.deepEqual(await locks(), [])
  const latest = await bucket.getJson(layout.revision((await bucket.list(layout.revisions)).length))
  assert.ok(latest.files['notes.md'])
})
