<div align="center">
  <img src="ExcalidrawZ/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" alt="DSH-iPad icon" width="128" />
  <h1>DSH-iPad</h1>
  <p><b>Your next computer might not be a computer.</b></p>
  <p>An iPad workbench for <a href="https://github.com/deepseek-ai">DeepSeek Harness (dsh)</a>: your machines, their files, and an Agent you approve step by step.</p>
  <p>English · <a href="README.zh-CN.md">简体中文</a></p>
</div>

> DSH-iPad is an unofficial community client for DeepSeek Harness. It is not affiliated with or endorsed by DeepSeek. iPad is a trademark of Apple Inc.

## What it is

DSH-iPad turns an iPad into the front end of a real computer. The Agent never runs on the iPad: it runs in dsh on one of your own machines over SSH, or in a cloud sandbox in your own Alibaba Cloud account. The iPad shows every step, previews the files, and answers the approvals.

The same app runs on iPad (full screen, Split View, Slide Over), iPhone, and Mac (Mac Catalyst).

## Features

**Hosts over SSH**
- Add any machine you can SSH into, with the account it already has. Nothing needs to be installed just to browse and transfer files.
- The host key fingerprint is shown before anything is sent; a changed key stops the connection.
- Log in with a key generated on the device. Log in once with a password and the app can install the public key for you.
- Show several hosts at once in one file tree.

**Files**
- Browse, preview, upload (resumable), download to the device, move, and delete.
- Previews for code, Markdown, images, PDF, SVG, HTML, CSV, audio and video, logs that follow new lines, and archive listings.
- Drag files in from other apps to upload; drag between folders to move; drag to another host to copy (relayed through the iPad, nothing kept on it).

**Agent on your host**
- Pick a host and the app starts `dsh web` there (bound to `127.0.0.1`, reached through the SSH tunnel). Each turn keeps running on the host if the iPad locks or goes offline.
- Each host has an Agent permission (Full access, Confirm first, Read only); the composer's mode (Agent, Agent Auto, Ask) can only narrow it. Both map to dsh permission presets.
- When a step needs approval, every device connected to that host can answer it; the first answer wins.
- Model: any Anthropic Messages compatible endpoint (for example DeepSeek's). The key is kept in the Keychain. On a host it reaches dsh through a one-off file that is deleted as soon as dsh reads it, and it is never kept in dsh's config.

**Cloud drive (optional)**
- Bring your own Alibaba Cloud OSS bucket and Function Compute. The device talks to them directly; there is no server of ours in between.
- The sandbox running dsh exists only while the Agent works. When idle, it saves to OSS and is destroyed.

## Requirements

- iPadOS / iOS 17 or later, or macOS with Mac Catalyst.
- For the Agent on a host: Node.js 24 or later and dsh on that host. The app checks for both and shows the command to install dsh.
- A model endpoint and API key.

## Building

1. Xcode 26.
2. Create `Config/Overrides.xcconfig` with your team:
   ```xcconfig
   DEVELOPMENT_TEAM = <YOUR_TEAM_ID>
   ```
3. Create `Config/Secrets.plist` (it is ignored by git). An empty plist is enough to build:
   ```xml
   <?xml version="1.0" encoding="UTF-8"?>
   <plist version="1.0"><dict/></plist>
   ```
4. Open the Xcode project in the repository root and run the app scheme (the first one in the scheme list).

Design notes and the full behaviour of the workbench are in [REMOTE_WORKBENCH.md](REMOTE_WORKBENCH.md) (Chinese).

## License

[MIT](LICENSE).
