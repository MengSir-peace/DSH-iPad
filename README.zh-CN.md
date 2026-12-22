<div align="center">
  <img src="ExcalidrawZ/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" alt="DSH-iPad 图标" width="128" />
  <h1>DSH-iPad</h1>
  <p><b>你的下一台电脑，未必是电脑。</b></p>
  <p>iPad 上的 <a href="https://github.com/deepseek-ai">DeepSeek Harness（dsh）</a>工作台：你的机器、机器上的文件，还有一个每一步都由你把关的 Agent。</p>
  <p><a href="README.md">English</a> · 简体中文</p>
</div>

> DSH-iPad 是 DeepSeek Harness 的非官方社区客户端，与 DeepSeek 无关，也未经其认可。iPad 是 Apple Inc. 的商标。

## 这是什么

DSH-iPad 把 iPad 变成一台真电脑的前台。Agent 不在 iPad 上跑，它跑在你自己机器上的 dsh 里（经 SSH 连接），或者跑在你自己阿里云账号下的云端沙箱里。iPad 负责显示每一步、预览文件、回答审批。

同一个 App 可以在 iPad（全屏、分屏、侧拉）、iPhone 和 Mac（Mac Catalyst）上用。

## 功能

**SSH 主机**
- 添加任何一台你能 SSH 登录的机器，用它上面已有的账户。只是浏览和传文件的话，服务器上不用装任何东西。
- 发送任何凭据之前先显示主机公钥指纹；主机密钥变了会立即停止连接。
- 用设备上生成的密钥登录。也可以先用一次密码登录，让 App 帮你把公钥装上。
- 一棵文件树里可以同时显示多台主机。

**文件**
- 浏览、预览、上传（断点续传）、下载到设备、移动、删除。
- 预览代码、Markdown、图片、PDF、SVG、HTML、CSV、音视频，日志会跟随新内容，压缩包可以看目录。
- 从其他 App 拖进来就是上传；在文件夹之间拖是移动；拖到另一台主机是复制（经 iPad 中转，iPad 上不留文件）。

**在你的主机上跑 Agent**
- 选一台主机，App 就在那台机器上启动 `dsh web`（只绑 `127.0.0.1`，经 SSH 隧道连接）。iPad 锁屏或断网，这一轮也会在主机上继续跑完。
- 每台主机有一个 Agent 权限（完全访问、执行前确认、只读）；输入框的模式（Agent、Agent Auto、Ask）只能在它之下再收紧。两者一起换算成 dsh 的权限预设。
- 需要审批时，连着这台主机的每台设备都能确认，谁先点算谁的。
- 模型：任何兼容 Anthropic Messages 的接口（比如 DeepSeek 的）。Key 存在钥匙串里；交给主机上的 dsh 时只经过一个读完即删的临时文件，不会写进 dsh 的配置。

**云盘（可选）**
- 用你自己的阿里云 OSS 存储桶和函数计算（FC）。设备直接和它们通信，中间没有我们的服务器。
- 跑 dsh 的沙箱只在 Agent 工作时存在，闲置后把工作存回 OSS 再销毁。

## 运行要求

- iPadOS / iOS 17 及以上，或者 macOS（Mac Catalyst）。
- 要在主机上跑 Agent：那台主机需要 Node.js 24 及以上和 dsh。App 会检查这两样，缺 dsh 时给出安装命令。
- 一个模型接口和 API Key。

## 编译

1. Xcode 26。
2. 新建 `Config/Overrides.xcconfig`，写上你的开发团队：
   ```xcconfig
   DEVELOPMENT_TEAM = <YOUR_TEAM_ID>
   ```
3. 新建 `Config/Secrets.plist`（已被 git 忽略）。只是编译的话，空的 plist 就够：
   ```xml
   <?xml version="1.0" encoding="UTF-8"?>
   <plist version="1.0"><dict/></plist>
   ```
4. 打开 `ExcalidrawZ.xcodeproj`，运行 `ExcalidrawZ` scheme。

工作台的设计说明和完整行为见 [REMOTE_WORKBENCH.md](REMOTE_WORKBENCH.md)。

## 许可证

[MIT](LICENSE)。
