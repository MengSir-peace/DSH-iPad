// Against the real bucket and FC: does what the App's SoloCloud does to start a sandbox, over the
// same raw HTTP (create, the process API with Connect JSON), then waits for the agent to be ready,
// commits as a device would, and stops the sandbox. Uses a fresh prefix and the fake model.
// OSS_ACCESS_KEY_ID OSS_ACCESS_KEY_SECRET FC_SANDBOX_API_KEY [OSS_BUCKET OSS_REGION] node test/solo-probe.mjs [--keep]
import { createHash } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { OssBucket } from '../lib/oss.mjs'
import { SoloLayout } from '../lib/solo.mjs'

const env = process.env
const region = env.OSS_REGION ?? 'cn-beijing'
const bucketName = env.OSS_BUCKET ?? 'agent-anywhere-test'
const prefix = `solo-probe/${Date.now()}`
const layout = new SoloLayout(prefix)
const bucket = new OssBucket({ bucket: bucketName, region, credentials: () => ({ accessKeyId: env.OSS_ACCESS_KEY_ID, accessKeySecret: env.OSS_ACCESS_KEY_SECRET }) })
const api = `https://api.${region}.e2b.fc.aliyuncs.com`
const domain = `${region}.e2b.fc.aliyuncs.com`
const t0 = Date.now()
const mark = text => console.log(`${((Date.now() - t0) / 1000).toFixed(1)}s ${text}`)
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))

async function fc(method, path, body) {
  const response = await fetch(api + path, { method, headers: { 'X-API-KEY': env.FC_SANDBOX_API_KEY, ...body ? { 'content-type': 'application/json' } : {} }, body: body && JSON.stringify(body) })
  const text = await response.text()
  if (!response.ok && response.status !== 404) throw new Error(`fc ${method} ${path} ${response.status} ${text.slice(0, 300)}`)
  return response.status === 404 ? null : text === '' ? {} : JSON.parse(text)
}

const envelope = json => { const data = Buffer.from(JSON.stringify(json)); const head = Buffer.alloc(5); head.writeUInt32BE(data.length, 1); return Buffer.concat([head, data]) }
async function run(sandbox, command, envs = {}) {
  const response = await fetch(`https://49983-${sandbox.sandboxID}.${sandbox.domain ?? domain}/process.Process/Start`, {
    method: 'POST',
    headers: {
      'content-type': 'application/connect+json', 'connect-protocol-version': '1', authorization: `Basic ${Buffer.from('user:').toString('base64')}`,
      'e2b-sandbox-id': sandbox.sandboxID, 'e2b-sandbox-port': '49983', 'keepalive-ping-interval': '50',
      ...sandbox.envdAccessToken ? { 'x-access-token': sandbox.envdAccessToken } : {},
    },
    body: envelope({ process: { cmd: '/bin/bash', args: ['-l', '-c', command], envs }, stdin: false }),
  })
  const data = Buffer.from(await response.arrayBuffer())
  if (response.status !== 200) throw new Error(`envd ${response.status} ${data.toString().slice(0, 300)}`)
  let offset = 0, stdout = '', stderr = '', exit
  while (offset + 5 <= data.length) {
    const flags = data[offset]; const length = data.readUInt32BE(offset + 1)
    const object = JSON.parse(data.subarray(offset + 5, offset + 5 + length).toString() || '{}'); offset += 5 + length
    if (flags & 2) { if (object.error) throw new Error(`envd: ${JSON.stringify(object.error)}`); continue }
    const event = object.event ?? {}
    if (event.data?.stdout) stdout += Buffer.from(event.data.stdout, 'base64')
    if (event.data?.stderr) stderr += Buffer.from(event.data.stderr, 'base64')
    if (event.end) exit = event.end.exitCode ?? 0
  }
  if (exit !== 0) throw new Error(`exit ${exit}: ${stderr.slice(-400)}`)
  return stdout
}

const here = dirname(fileURLToPath(import.meta.url))
const core = execFileSync('tar', ['--no-mac-metadata', '--no-xattrs', '-czf', '-', '-C', join(here, '..'), 'bin', 'lib', 'plugin', 'package.json'], { env: { ...env, COPYFILE_DISABLE: '1' } })
const coreKey = layout.core ? layout.core(createHash('sha256').update(core).digest('hex')) : `${prefix}/runtime/relay-core-${createHash('sha256').update(core).digest('hex')}.tgz`
await bucket.put(coreKey, core, { type: 'application/gzip' })
mark('relay core uploaded')
await bucket.putJson(layout.gen(1), { gen: 1, device: 'probe', at: Date.now() }, { create: true })
const sandbox = JSON.parse(JSON.stringify(await fc('POST', '/sandboxes', {
  templateID: 'base', metadata: { app: 'excalidrawz-solo', drive: 'probe', gen: '1' }, timeout: 600,
  secure: true, allow_internet_access: true, network: { allowPublicTraffic: false }, autoPause: false, autoResume: { enabled: false },
})))
mark(`sandbox ${sandbox.sandboxID} created (domain ${sandbox.domain ?? '-'}, envd token ${sandbox.envdAccessToken ? 'yes' : 'no'}, traffic token ${sandbox.trafficAccessToken ? 'yes' : 'no'})`)
await bucket.putJson(`${layout.cloud(1)}sandbox.json`, { sandboxId: sandbox.sandboxID, domain: sandbox.domain ?? domain, createdAt: Date.now() })
const sign = key => bucket.presign('GET', key, { internal: true, seconds: 3600 })
let ok = false
try {
  const out = await run(sandbox, [
    'set -e', 'rm -rf /tmp/relay-core && mkdir -p /tmp/relay-core', 'curl -fsS "$RELAY_CORE_URL" | tar -xzf - -C /tmp/relay-core',
    'setsid nohup bash /tmp/relay-core/bin/solo-boot.sh > /tmp/relay-boot.log 2>&1 < /dev/null &', 'echo started',
  ].join('\n'), {
    RELAY_CORE_URL: sign(coreKey), RELAY_RUNTIME_URL: sign('relay/runtime/relay-runtime-0.2.2-rc.1.tgz'), RELAY_DEBS_URL: sign('relay/runtime/debs-trixie-amd64.tgz'),
    RELAY_PYLIBS_URL: sign('relay/runtime/pylibs-cp313-x86_64.tgz'), RELAY_FAILED_URL: bucket.presign('PUT', `${layout.cloud(1)}failed.json`, { internal: true }),
    RELAY_SOLO_CONFIG: JSON.stringify({ bucket: bucketName, region, prefix, driveId: 'probe', gen: 1, path: '/home/user/云盘', title: '云盘' }),
    RELAY_OSS_CREDENTIALS: JSON.stringify({ accessKeyId: env.OSS_ACCESS_KEY_ID, accessKeySecret: env.OSS_ACCESS_KEY_SECRET }),
    RELAY_AUTHORIZED_KEYS: '', RELAY_DRIVE_PATH: '/home/user/云盘', RELAY_MODEL_ID: 'mock-model', RELAY_MODEL_BASE_URL: 'mock:', DEEPSEEK_API_KEY: 'mock',
  })
  mark(`boot command ran: ${out.trim()}`)
  for (let i = 0; i < 90 && !ok; i += 1) {
    const listed = (await bucket.list(layout.cloud(1))).map(e => e.key.split('/').at(-1))
    if (listed.includes('failed.json')) { console.log('FAILED:', JSON.stringify(await bucket.getJson(`${layout.cloud(1)}failed.json`))); break }
    if (listed.includes('ready.json')) {
      const ready = await bucket.getJson(`${layout.cloud(1)}ready.json`)
      mark(`ready: ssh ${ready.sshPort} web ${ready.webPort} user ${ready.sshUser} hostKey ${ready.hostKey?.slice(0, 20)}… token ${ready.webToken ? 'yes' : 'no'}`)
      ok = true
    } else await sleep(2000)
  }
  if (ok) {
    // A device's edit, then the agent brings it in and commits on top.
    const data = Buffer.from('来自探针')
    const sha = createHash('sha256').update(data).digest('hex')
    await bucket.put(layout.blob(sha), data)
    const head = (await bucket.list(layout.revisions)).length
    const parent = head === 0 ? { files: {}, sessions: {}, attachments: [] } : await bucket.getJson(layout.revision(head))
    await bucket.putJson(layout.revision(head + 1), { rev: head + 1, parentRev: head, holder: 'device', epoch: 1, createdAt: Date.now(), files: { ...parent.files, '探针/a.md': { type: 'file', sha, size: data.length, exec: false } }, sessions: parent.sessions, attachments: parent.attachments }, { create: true })
    mark(`device committed rev ${head + 1}`)
    for (let i = 0; i < 20; i += 1) {
      const there = await run(sandbox, 'cat "/home/user/云盘/探针/a.md" 2>/dev/null || true')
      if (there === '来自探针') { mark('the sandbox pulled the device\'s edit'); break }
      await sleep(1500)
    }
    await run(sandbox, 'echo 沙箱写的 > "/home/user/云盘/探针/b.md"')
    for (let i = 0; i < 20; i += 1) {
      const revs = await bucket.list(layout.revisions)
      const latest = await bucket.getJson(revs.at(-1).key)
      if (latest.files['探针/b.md'] !== undefined) { mark(`the sandbox committed rev ${latest.rev} (holder ${latest.holder})`); break }
      await sleep(1500)
    }
    await fc('POST', `/sandboxes/${sandbox.sandboxID}/timeout`, { timeout: 300 })
    mark('timeout set to 300s')
    const activity = await bucket.getJson(`${layout.cloud(1)}activity.json`)
    mark(`activity: ${JSON.stringify(activity)}`)
  }
  console.log((await run(sandbox, 'tail -n 25 /tmp/relay-boot.log; echo ---; tail -n 25 /home/user/.relay/agent.log 2>/dev/null || true')).replace(/(Signature|security-token|OSSAccessKeyId)=[^&\s"]+/g, '$1=…'))
} finally {
  if (!process.argv.includes('--keep')) {
    await fc('DELETE', `/sandboxes/${sandbox.sandboxID}`)
    mark('sandbox stopped')
  }
}
console.log(ok ? 'PROBE OK' : 'PROBE FAILED', `prefix ${prefix}`)
