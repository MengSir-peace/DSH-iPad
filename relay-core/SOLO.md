# A drive with no control plane

The App (iPad, iPhone) keeps the drive in the person's own OSS bucket and starts the Agent's FC
sandbox itself. Nothing else runs. Every object below has a single writer, or is written once with
`x-oss-forbid-overwrite: true`, so two writers never overwrite each other: the second one gets 409
`FileAlreadyExists` and knows someone was first. The Node side is `lib/solo.mjs` (`SoloLayout`,
`SoloControl`); the App's is `Cloud/Solo/` (`SoloLayout`, `SoloCloud`). Keep the two in step.

`P` is the prefix the person chose. Numbers are zero-padded to ten digits so they list in order.

| Key | Written by | How | What |
| --- | --- | --- | --- |
| `P/blobs/<sha256>` | anyone | plain | file contents, by hash |
| `P/drive/revisions/<rev>.json` | the sandbox, or a device | once | `{ rev, parentRev, holder, epoch, createdAt, files, sessions, attachments }`, Writing `parentRev + 1` and being refused means `revision/behind` |
| `P/drive/head.json` | whoever wrote the latest revision | plain | `{ rev }`: a hint where to start listing |
| `P/drive/folders/<name>` | a device | plain | an empty folder; `name` is percent-encoded |
| `P/drive/gens/<n>.json` | a device | once | the claim to start sandbox `n`: `{ gen, device, at }`. The newest claim is the only sandbox allowed to write |
| `P/drive/cloud/<n>/sandbox.json` | the device that claimed `n` | plain | `{ sandboxId, domain, envdAccessToken, trafficAccessToken, createdAt }` |
| `P/drive/cloud/<n>/ready.json` | sandbox `n` | plain | `{ sshPort, webPort, webToken, sshUser, hostKey, at }`, once `dsh web` is up |
| `P/drive/cloud/<n>/activity.json` | sandbox `n` | plain | `{ gen, running, pending, locks: { path: owner }, at }` |
| `P/drive/cloud/<n>/failed.json` | sandbox `n`'s boot | signed PUT | `{ message, at }` |
| `P/drive/cloud/<n>/stopped.json` | a device | plain | the device saw sandbox `n` gone (timed out, or stopped) |
| `P/drive/notices/<id>.json` | the sandbox | plain | `{ id, kind, side, at, path?, copy?, count?, total?, message? }` |
| `P/drive/notices/<id>.resolved.json` | a device | plain | `{ action, at }` |
| `P/drive/plain/<sha>.jsonl` | the sandbox | plain | a zstd session log (`sha` is the compressed blob's) as text, for devices |
| `P/devices/<id>.json` | that device | plain | `{ name, kind, publicKey, at }`; sandboxes let these keys in |
| `P/runtime/relay-core-<sha>.tgz` | a device | plain | the relay core the App carries; the boot runs it |

The runtime (Node, dsh, `bridge.py`; `runtime/build-runtime.sh`), the sshd and bubblewrap packages
(`runtime/build-debs.py`) and the Office libraries (`runtime/build-pylibs.mjs`) are archives in the
bucket. The App finds their keys in
`P/runtime/manifest.json` (`{ runtime, debs, pylibs }`, full keys), or the defaults
`relay/runtime/relay-runtime-0.2.2-rc.1.tgz`, `relay/runtime/debs-trixie-amd64.tgz`,
`relay/runtime/pylibs-cp313-x86_64.tgz`.

## A sandbox's life

1. A device wants the Agent and sandbox `n` isn't usable. It writes `gens/<n+1>.json` (once). If
   that's refused, another device is starting one: it waits for that one instead.
2. It stops sandbox `n` if it still exists, creates `n+1` through FC's E2B API (`timeout` 30 minutes,
   metadata `{ app: "excalidrawz-solo", drive, gen }`), writes `cloud/<n+1>/sandbox.json`, uploads
   its relay core if the bucket lacks it, and runs `bin/solo-boot.sh` through the sandbox's process
   API with signed URLs and temporary credentials in the environment.
3. The agent (`bin/agent.mjs --solo`) writes `ready.json` once `dsh web` answers; the device then
   connects over the sandbox's WebSocket bridge as before.
4. The device sets the sandbox's timeout: 30 minutes when a turn starts, 5 minutes once it ends or
   the person stops using it. FC deletes the sandbox when it runs out. The agent commits at the end
   of every turn and every few seconds meanwhile, so nothing is left in the sandbox alone.
5. A device that finds the sandbox gone writes `stopped.json`. The next turn is step 1.

A sandbox sees a newer claim within a few seconds and stops writing: its lease is lost, as when a
control plane fences it off.
