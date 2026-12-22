#!/usr/bin/env node
// The drive's agent in a cloud sandbox, keeping the drive in OSS itself:
// relay agent --side cloud --solo <config.json> --path <folder> --dsh-home <dir> [--dsh-bin <dsh> ...]
import { readFileSync } from 'node:fs'
import { parseArgs } from 'node:util'
import { RelayAgent } from '../lib/agent.mjs'
import { SoloControl } from '../lib/solo.mjs'

const { values: flags } = parseArgs({
  strict: false,
  options: Object.fromEntries(['solo', 'path', 'side', 'dsh-home', 'dsh-bin', 'patch', 'web-port', 'ssh-port', 'host-key-file']
    .map(name => [name, { type: 'string' }])),
})
const agent = new RelayAgent({
  client: new SoloControl(JSON.parse(readFileSync(flags.solo, 'utf8'))), root: flags.path, dshHome: flags['dsh-home'], side: flags.side,
  ...flags['dsh-bin'] === undefined ? {} : { dsh: { bin: flags['dsh-bin'], patch: flags.patch, port: Number(flags['web-port']), sshPort: Number(flags['ssh-port'] ?? 0), hostKeyFile: flags['host-key-file'] } },
})
await agent.start()
const stop = async () => { await agent.stop(); process.exit(0) }
process.on('SIGTERM', stop)
process.on('SIGINT', stop)
