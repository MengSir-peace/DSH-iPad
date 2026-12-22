# 远程工作台(iPad)

App 的界面就是「远程工作台」(iPad 全屏、分屏、侧拉,iPhone,Mac Catalyst 都是):左边是主机和文件,中间是标签页预览,右边是 Agent。Agent 只在远程主机或云端上运行,两边都由 dsh(DeepSeek Harness)执行,iPad 显示每一步、回答它的审批;iPad 本机不跑 Agent,也不列本机文件。交互原型见 [docs/remote-workbench-prototype.html](docs/remote-workbench-prototype.html)(浏览器直接打开)。

SSH 是工作台的通用能力:用户在 App 里添加任意一台自己的机器,用那台机器上已有的账户登录,浏览、预览、传文件都不需要在服务器上装任何东西;要让 Agent 在那台机器上运行时,才需要那台机器上装好 dsh。

## 界面

工作台的界面全部是自己的视图,样式取自交互原型(`docs/remote-workbench-prototype.html`):颜色、尺寸和基础控件在 `components/RemoteWorkbench/WorkbenchTheme.swift`(`WB`)。对话存在 Core Data(`AIEngine/ChatStore.swift`),每一步由 `HandoffStore` 从远程主机或云端读回来追加。

| 区域 | 内容 |
|---|---|
| 左栏 · 文件 | 顶部是主机条:显示中的主机各一个芯片(点芯片跳到它的分段;名字超过约 14 个英文字符宽就截断),放不下时边缘渐隐,右侧「+N」说明还有几台没露出来(点它打开主机清单);文件树滚动时,主机条跟着滚到树顶那台主机的芯片。右侧的勾选按钮选择同时显示哪些主机(可多选,至少留一台;一台都没勾时显示主机列表里的第一台)。同步文件夹在最上面,下面按主机列表一台一段;还没有主机时树里写明并给「添加主机」;每段头部是「主机名 · ~/」,可以折叠,滚动时钉在顶部;头部右侧的菜单里有远程根目录(`~` 或 `/`)、多地址时的「路线」、连接 / 断开、显示隐藏文件、刷新;没连上的远程主机在头部下面显示「连接」和失败原因,不影响其他分段。目录按需加载。分段头部有 +(「导入…」「新建文件夹」),文件夹的长按菜单里也有这两项:放进选中的文件夹或选中文件所在的文件夹,没有选中时放进这台主机树的根目录;没连上时先连接。导入就是上传,进度在底部面板的「传输」里,传完的项目带「新」标记。拖放也跨主机:从其他 App 拖到文件夹(或分段头部 = 它的根目录)就是上传;拖到同一台主机的另一个文件夹就是移动(服务器上改名,重名改成「名字 2」,打开的标签、展开和选中跟着走);拖到另一台远程主机的文件夹(或它的分段头部)就是复制,原件留着:经 iPad 中转,从一台读一块就写一块到另一台,iPad 上不落盘;文件夹先列清单,超过 500 个文件或 1 GB 先问一次;重名改成「名字 2」;没连上的主机先连接。任何传输进行中,文件树下方都有进度卡片(名字、百分比、已传 / 总大小、「来源 → 目标」、取消),状态栏也显示「正在复制 …」。远程行拖到其他 App(分屏的「文件」App 等)时,对方收下才开始取文件,行上显示进度。行的长按菜单:发给 Agent、拷贝路径、下载到 iPad(文件夹也可以,放进这台设备的 Downloads,iPad 上在「文件」App 里能看到)、分享(文件,先取到 iPad 的临时副本)、导入 / 新建文件夹(文件夹)、删除(先确认;文件夹用一条 `rm -rf` 删,记进「命令」,不行时改用 SFTP 逐个删)。删除、移动、取副本时那一行变淡并转圈。下载文件夹前先列出全部内容:超过 500 个文件或 1 GB 先问一次,超过 1 万项不下载;符号链接和管道等特殊文件跳过。远程分段会自动刷新(见下文「远程自动刷新」),头部菜单里可以按主机关掉。Agent 的只读权限不限制用户自己的上传、下载、新建、移动和删除 |
| 左栏 · 主机 | 「配对我的电脑」(配对后是这台电脑和同步设置)+ 已添加的主机,每张卡片右侧的开关控制是否显示在「文件」里(最后一台不能关),点卡片本体显示它并回到「文件」;远程主机的 Agent 权限三段选择就在卡片上;长按可连接、断开、复制 SSH 命令、删除;「添加主机」进入添加流程,添加成功后自动显示 |
| 中间 | 标签栏;文件工具栏(路径、类型、大小、发给 Agent;下载到 iPad 的文件没有「发给 Agent」);预览区;底部面板(命令记录、传输) |
| 右栏 | 工作台自己的 Agent(`components/RemoteWorkbench/Agent/`):顶栏(模型、历史对话、新对话、说明在哪运行的胶囊),对话行(用户气泡带引用的文件、Agent 文字、工具行把调用和结果合成一行、命令输出卡片、远程审批卡片),输入框(左下角是模式菜单:Agent、Agent Auto、Ask,实体键盘 ⇧Tab 轮换;模式决定远程那一轮怎么审批,见下文;Agent Auto 只对当前对话生效,琥珀色提示条提醒它开着,新对话回到 Agent;实体键盘 Return 发送、远程一轮还在跑时再发会排队),下方一行说明在哪运行。新对话的开始页先选在哪里运行(同步文件夹、远程主机、添加主机、配对电脑),再列出可以接着做的任务和最近的文件;选好主机后开始页写明「dsh 已就绪」并给一个建议。以前 iPad 本机 Agent 的对话在历史里还在,只能看,输入框换成「新对话」。没有打开任何标签时铺满,打开文件后收到右侧。工作台记住自己的会话 |
| 窗口宽度 | 按工作台实际宽度排版(`RemoteWorkbenchState.layout(forWidth:)`):≥ 1000pt(横屏、13 英寸竖屏)左栏 + 标签页 + Agent 三栏;640–1000pt(11 英寸竖屏、分屏一半 / 三分之二)左栏变成抽屉,标签栏或铺满时的 Agent 顶栏最左侧的按钮拉出,点遮罩或打开文件收起;< 640pt(三分之一分屏、侧拉、11 英寸分屏一半)顶部分段「浏览 / 编辑 / Agent」一次显示一块,打开文件自动切到「编辑」,最后一个标签关掉回到「浏览」,Agent 用停靠时的紧凑排法,状态栏只留连接和传输。三块在窄窗口里都保持挂载,拖动分屏条时打开的文件不重新加载 |
| 底部状态栏 | 显示中的远程主机的连接情况(一台:状态和走的地址;多台:「2 台已连接 · 1 台连接失败」;一台都没有:「没有显示的主机」),正在上传或下载的文件,当前对话的模型(远程那边报上来之后) |

预览按扩展名决定(`WorkbenchFileKind.detect`):

- **代码**:TextKit 1 的 `UITextView`(非连续布局,只排版屏幕上的部分)+ 固定左侧的行号栏(只画可见行)+ 系统「查找」栏 + 选择复制;只读前 512 KB,先显示纯文本、后台跑 Highlightr(highlight.js 11.11,约 190 种语法)再原位换成带颜色的文本,滚动位置不动;超过 8000 字符的行截断(压缩过的 JS 会卡死排版)。语法按文件名 / 扩展名(`WorkbenchLanguages.swift`)、`#!` 行和 `<?xml` / `<!doctype html` / JSON 开头识别;Markdown 里的代码块用同一套颜色。
- **Markdown**(MarkdownUI)、**图片**、**PDF**(复用 `PDFViewRepresentable`)、**日志**(只读末尾 64 KB,可跟随新内容)。
- **SVG / HTML**:WebKit 渲染,脚本关闭、所有 http(s)/ftp/ws 请求被内容规则拦掉、非持久存储、无 base URL、点链接不跳转;SVG 经 `<img>` 显示(规范上不会跑脚本也不加载外部资源),放在白底上;顶部「预览 / 源码」切换。
- **CSV / TSV**:RFC 4180 解析(引号、换行、CRLF、BOM),自动识别 `,` `;` Tab `|`,表头固定、行号、斑马纹,最多 1 万行;可切到源码。
- **音频 / 视频**(`mp3 m4a aac wav aiff caf flac` / `mp4 m4v mov`):AVPlayer。iPad 上的文件直接播;远程文件由 `AVAssetResourceLoaderDelegate` 把 AVFoundation 的字节范围请求翻译成 SFTP 范围读取,边播边取、能拖动进度,不先下载。`mkv avi webm` 等 AVFoundation 不认的格式仍是下载。
- **压缩包**(`zip jar war aar apk ipa tar tar.gz tgz`):只读目录,不下载整个包。zip 从文件末尾读中央目录(含 ZIP64,非 UTF-8 的名字按 GB 18030 解);tar 读头部、跳过文件内容;tar.gz 从头流式解压到列完为止(最多读前 32 MB 压缩数据,否则标「只列出一部分」)。显示为可折叠的目录树,文件夹大小为内容之和。`7z rar bz2 xz zst` 暂不支持,仍是下载。
- **Excalidraw 文件**:没有特殊处理,`.excalidraw` / `.excalidrawlib` 按文本看,`.excalidraw.png` / `.excalidraw.svg` 按图片看。
- **Office 和 iWork**:取到本机后用系统的 QuickLook 在标签里渲染。
- **其他二进制**:下载到 iPad 后用快速查看或分享。

「发给 Agent」把文件作为 `@引用` 附在下一条消息后面;对话已经在某台主机上运行时,只能引用那台主机的文件,发出去时换成那台机器上的真实路径。

接下来要做的(代码已开头,未接入编译):底部面板的原生终端(SwiftTerm + Citadel PTY,`WorkbenchEditor/native-wip/WorkbenchTerminal.swift`),以及内嵌 VS Code 引擎做编辑、Markdown 预览和改动审阅(`WorkbenchEditor/`,monaco-vscode-api)。


左栏标题右侧的齿轮直接打开设置(通用页,临时诊断日志的开关、级别、导出和清空在 设置 › 通用 › Temporary Diagnostics),SSH 每次探测 / 连接都会记一条 `remote.ssh.*` 事件(地址、端口、耗时、原因)。每台设备都是工作台(iPad、iPhone、Mac Catalyst),窄窗口用紧凑排法。

## SSH

- 协议栈:[Citadel](https://github.com/orlandos-nl/Citadel) **0.11.1(锁定版本)**,依赖 [Joannis/swift-nio-ssh](https://github.com/Joannis/swift-nio-ssh) 0.3.x 和 swift-nio。App 目标直接链接 `Citadel`、`NIOSSH`、`NIOCore` 三个产品。建议把这三个仓库 fork 到自己名下再改 URL。
- 密钥:iPad 第一次需要时生成一把 Ed25519 私钥(CryptoKit),存在钥匙串,不同步、不导出。公钥按 OpenSSH 格式显示,可复制。
- 主机身份:添加主机时先**只读取主机公钥、不发送任何凭据**,用户对照 `ssh-keygen -lf /etc/ssh/ssh_host_*_key.pub` 核对指纹后才保存。之后每次连接都校验同一把公钥;一台主机可以有多个地址(局域网、公网、Tailscale…),按顺序尝试,任何一个地址给出不同的公钥都会立刻停止并报错。
- 认证:iPad 密钥(推荐)或钥匙串里的密码。可以选「先用一次密码登录,自动把公钥装进 `~/.ssh/authorized_keys`」,装完改用密钥,密码不保存。
- 地址:每个地址可以带自己的端口(`example.com:2222`、`[fd00::2]:2222`),不带时用主机的端口;也可以直接粘贴 `root@host`、`ssh://…`、`ssh -p 2222 me@host`,用户名一栏留空时取命令里的用户名。旧版本存下的 `user@host` 地址连接时会去掉 `user@`。
- 算法:探测和连接都用 Citadel 的 `SSHAlgorithms.all`,在 NIOSSH 默认(AES-GCM、ECDH / Curve25519、Ed25519 / ECDSA 主机密钥)之外加上 AES-128-CTR(hmac-sha1 / sha2)、DH group14、`ssh-rsa`,兼容 Dropbear、NAS、路由器和只开 CTR 的 sshd。附加的算法排在后面,已经钉住 Ed25519 / ECDSA 主机密钥的主机不受影响。仍不支持 chacha20-poly1305、只接受 `rsa-sha2-*` 的 RSA 主机密钥。
- 超时:TCP 连接 8 秒;Citadel 另有一个写死的 10 秒「握手 + 登录」超时,从 TCP 连接之前就开始计时。两者报同一个 `ChannelError.connectTimeout`,按时长区分:10 秒的提示「端口能连上,但没有完成 SSH 登录」。
- 外部连接命令:每台主机都能复制等价的终端命令(`ssh [-p 端口] 用户@地址`,每个地址一条),核对指纹时也会显示。
- 生命周期:连接只在前台存在。App 进后台时断开,回到前台自动重连之前连着的主机;前台每 25 秒心跳一次,断了就重连。
- 下载:SFTP 每次 1 MB 分块写到目标文件夹里的 `.<名字>.partial`(都放进 `Documents/Downloads`),中断后从已下载的位置继续,完成后改名。文件夹先在开始前列好清单,在隐藏的 `.<名字>.partial` 文件夹里逐个下载(每个文件也走自己的 `.partial`),续传时跳过大小已对上的文件,全部完成后整个改名出现;这时名字被占了就改成「名字 2」。
- 主机之间复制(拖动):每个文件写到目标主机的 `.<名字>.partial`,读下一块和写这一块同时进行,写完改名;中断(切到后台等)后从 partial 的大小继续,文件夹跳过已改名到位的文件。取消时删掉正在写的 partial,已完成的文件留着。
- SFTP 读写都同时挂 16 个请求(读每块 64 KB,一次回复不足时补读;写每片 32 KB),局域网上不再按「一块一个往返」的速度走。
- 远程文件的临时副本(分享、快速查看、拖到其他 App):放在 `Caches/WorkbenchRemoteCopies/<id>/`,服务器上的大小和修改时间没变就直接复用,App 启动时清空。同一个文件同时被要多次时只取一次。准备中在「文件」底部和预览页显示进度,可以取消。

### 远程自动刷新

SFTP 没有变更通知,所以靠查:App 在前台时,每轮对每台已连接、没关自动刷新的主机,stat 显示着的根目录和展开着的文件夹,修改时间变了才重新列;再 stat 打开着的远程文件,大小或修改时间变了就重新读预览,服务器上删了就显示读取失败。修改时间只精确到秒,所以内容刚变过(或刚列出)的文件夹下一轮再列一次。间隔 5 秒,连续 3 轮没变化放慢到 15 秒,6 轮后 30 秒;Agent 跑完远程命令或改了远程文件、App 回到前台时马上查一轮并回到 5 秒。进后台时停。自动刷新出来的新文件不带「新」标记。服务器上常驻 `inotifywait` 实时推送(第三层)暂不做,等真机试用后再看是否需要。
- 上传:先把从「文件」App 选中的内容复制到 `Caches/WorkbenchUploads/<id>/`(「文件」App 给的访问权限切到后台后可能失效,复制件不会;从其他 App 拖进来的先收到 `incoming-<id>/` 再挪过去,不再复制第二遍),再每次 1 MB 写到远程的 `.<名字>.partial`,中断后按它已有的大小接着写,完成后改名;重名改成「名字 2」。文件夹先建目录再逐个传文件,续传时已经改好名的文件跳过。取消会删掉远程的 `.partial` 和本机复制件;App 重启时清掉残留的复制件。

## Agent 在哪里运行

iPad 上不跑 Agent。新对话先选运行位置,之后一直在那里:

| 位置 | 怎么来 | 谁执行 |
|---|---|---|
| 云端的同步文件夹 | 配对电脑后,开始页或胶囊菜单里「在「文件夹」里新建任务」 | 云端沙箱里的 dsh,见 `multi-device-relay` 的设计文档 |
| 远程主机 | 开始页点主机,或胶囊菜单「在远程主机上运行」 | 那台机器上的 dsh(`dsh web`,App 经 SSH 启动和连接),见下文 |

顶栏的胶囊只在还没选位置的新对话里有菜单;对话开始后它只说明在哪运行,点了没反应。没有保存任何主机、又只连着一个云盘时,新对话不用选:胶囊直接写「云端」,点发送就在这个云盘里新建任务,沙箱起来后这条消息自动发出(发送前选的 Agent Auto 会带过去)。

模型在 **设置 › 模型** 里填一次(地址、模型、Key,Anthropic Messages 兼容,地址不带 `/v1`):远程主机上的 dsh 用它启动(Key 只经环境变量交给 dsh,不写进远程机的文件);配对了电脑时,在这里保存也会交给云端并在那边验证。保存时还会从这台设备发一个很小的请求验证。Key 存在钥匙串里(沿用以前「AI」设置页的那一项)。

每台远程主机有一个 **Agent 权限**,添加主机时选,之后在主机卡片上改。它是上限,输入框的模式只能在它之下再收紧;每一轮开始前按两者换算成 dsh 的权限预设(`/permission <预设>`,`HandoffStore.dshPreset`):

| 主机权限 \ 输入框 | Ask | Agent | Agent Auto |
|---|---|---|---|
| 完全访问 | `locked` | `workspace-write`:主目录里直接改、直接跑命令,动主目录以外的要确认 | `danger-full-access`:什么都不问 |
| 执行前确认 | `locked` | `read-only`:直接读,写文件和会改动东西的命令都要确认 | 同 Agent(Auto 不能越过主机的设置) |
| 只读 | `locked` | `locked` | `locked` |

`locked` 是只读沙箱、审批策略 `never`:要改东西一律拒绝,不问。dsh 的沙箱在 Linux 上用 bubblewrap(没有就用 Landlock)。

需要确认时,**连着这台主机的每台设备都能确认,谁先点算谁的**:App 在远程机的 dsh 里装了自己的插件(`approvals.mjs`),审批和 Agent 的提问先停在插件里,不按 dsh 默认的顺序只交给第一个连上的客户端;各设备经同一条 SSH 隧道读它(`/pending`)、回答它(`/answer`),后到的回答得到 404。开对话的那台设备在对话里显示审批卡;别的设备(例如 Mac 上的 App,也添加了这台主机并连着)在工作台右下角显示「来自另一台设备上的对话」的审批卡(`HostApprovalInbox`,只看已连上的主机,不会为此去连接)。Agent 的提问只在开对话的那台设备上显示。以前用 Claude Code 开的对话不受主机权限影响,审批照旧跟随输入框的模式。

### 复制与选择文本

不支持编辑以前的问题、重试和在新对话中分支:远程那边的会话不能截断重来。

- **每轮回复下面的复制按钮**:每轮都有;最后一轮要等这一轮跑完、没有待确认的审批才出现。复制拷贝这一轮 Agent 的文字(Markdown 原文),点后图标短暂变成对勾。
- **选择文本**:Agent 回复是原生可选文字(只读的 `UITextView`,Markdown 行内样式转成富文本),长按就是 iOS 的选词:选择柄、拷贝/查询菜单,点对话里别处收起。用户气泡平时长按给菜单「复制」「选择文本」;选「选择文本」后气泡原地变成可选文字并全选,拖选择柄调整,点别处或选区清空就恢复成普通气泡。整轮回复的复制在操作栏里。

## 在远程主机上运行(dsh)

开始页点一台主机(或顶栏胶囊菜单「在远程主机上运行」)就在那台机器上开一个新对话,之后每一轮都由那台机器上的 **dsh** 执行,iPad 锁屏、断网都不影响。对话在哪开始就一直在哪;要换地方,开新对话(顶栏的「新对话」按钮)。

| 步骤 | 做什么 | 代码 |
|---|---|---|
| 选主机 | 已保存的主机;没核对过指纹的不能选 | `WorkbenchHandoffFlow.hostChoices` |
| 模型 | 设置 › 模型 没填完就停下,提示先去填 | `DshHostBackend.currentModel` |
| 检查 | 找 `dsh`(`command -v`、登录 shell、npm / nvm / volta 的常见位置)、`dsh --version`、`node --version`(要 24 以上);没有就给出安装命令 `npm install -g @deepseek-ai/dsh@0.2.2-rc.1`,装好后「重新检查」 | `DshRemote.probe` |
| 启动 | 在 `~/.excalidrawz/dsh/`(700)写 `start.sh`、`approvals.mjs`、`patch.yml`(模型地址和 ID、四个权限预设、插件;不含 Key),Key 写进 `key.tmp` 后由 `start.sh` 读出即删;`start.sh` 用 `setsid nohup` 起 `dsh --profile web --host 127.0.0.1`(自己的 `DSH_HOME`,不碰用户的 `~/.dsh`),在 28791 起找空端口,插件在 28991 起;等 dsh 打印出带令牌的地址后写 `web.json`(600)。已在跑、模型和文件版本都没变就直接用;模型或 Key 变了就重启(会话存在 `DSH_HOME` 里,重启后接着用) | `DshRemote.ensureWeb` |
| 连接 | 在这台主机已有的 SSH 会话上开两条 direct-tcpip 隧道(dsh web、插件),Remote API 和云端任务用的是同一个客户端 | `DshHostBackend` |
| 开始 | 在主目录开一个 dsh 会话,存记录;第一条消息起第一轮 | `HandoffStore.startOnHostDsh` |

**每一轮**:先按主机权限和输入框模式切换会话的预设(变了才切),再 `session/prompt`;iPad 每 1.5 秒读一次会话的事件流,翻译成对话行(路径加 `/remote/<主机>` 前缀),从插件取在等的审批和提问做成卡片,看到 `turn/end` 且会话不在运行时这一轮结束;排队的消息接着发。停止是 `session/cancel`。一轮中途切到 Agent Auto,只有「完全访问」的主机会把正在等的审批直接放行。

### Claude Code 对话

记录里没有 dsh 会话的对话,由那台机器上的 Claude Code CLI 接着跑(记录、脚本都在 `~/.excalidrawz/handoff/`);新对话只用 dsh,不检查、安装或登录 Claude Code(这些步骤的代码保留着,以后两者都支持时再接上)。

**每一轮**是一次 `claude -p --output-format stream-json --verbose`,第一轮带 `--session-id`,之后 `--resume`;由 `bin/run-turn.sh` 在远程机上脱离 SSH 会话运行(`trap '' HUP`),prompt、日志、退出码、pid 都在 `<对话>/turns/N.*`。iPad 每 1.5 秒从上次的偏移读日志(SFTP),把 `assistant` / `user(tool_result)` 事件翻译成普通消息追加进对话(工具名映射成 `fs_read`、`bash` 等,绝对路径加 `/remote/<主机>` 前缀,所以工具行的「打开」能用;远程的行带蓝色主机名角标)**审批跟随输入框的模式**,每一轮开始时读一次:Agent 用 `--permission-mode default` 并把问题转发到 iPad;Agent Auto 用 `bypassPermissions`,什么都不问(远程审批卡上也有「本对话切到 Agent Auto」,一轮中途切到 Auto 时正在等的问题直接放行);Ask 用 `dontAsk`,只读、需要确认的操作一律拒绝。转发用 `--permission-prompt-tool mcp__ipad__approve`,`bin/approve-mcp.py` 是一个 stdio MCP 服务,把问题写成 `approvals/<id>.json`,等 iPad 写 `<id>.answer`(最多 2 小时,`MCP_TOOL_TIMEOUT` 同步调大);iPad 轮询时把没回答的做成卡片。停止会 touch `stop`,等待中的问题一律拒绝并删掉,每轮开始时也清空 `approvals/`。Claude Code 的工作目录是 `<对话>/work`;要它看别处的文件,在消息里写路径或「发给 Agent」那台主机上的文件(发出去时是那台机器上的真实路径)。

**异常**:
- 断线:远程进程不受影响;iPad 侧 2、4、8…30 秒退避重连,蓝条显示「连接中断 · 已 n 分钟」,恢复后从偏移接着读。切到后台时 `RemoteConnectionManager` 关闭连接,回前台 `didBecomeActive` 让监控立刻重试。
- 远程进程没了却没有退出码(机器重启):起步 20 秒后 `kill -0` 不在 → 标为失败,给「重试」(同一会话 `--resume`)。
- 退出码非 0 或 `result.is_error`:失败行 + 重试;API Key 错误直接显示 Claude Code 的原话。
- 带迁移记录的对话:记录和迁移卡片照常显示;迁移没完成的只能「放弃」(对话留着,只读)。拉回过的对话只读。
- 删除对话:停监控、删 `handoff.json`;远程目录保留。

记录在 `AgentData/<对话>/state/handoff.json`(`HandoffRecord`),索引在 `RemoteWorkbench.handoffConversationIDs`;`HandoffStore` 是唯一的入口。模型和费用走远程机的 Anthropic 账号。

## 文件

```text
ExcalidrawZ/AIEngine/Remote/
  RemoteHost.swift               主机模型(含 Agent 权限、SSH 命令)、主机列表存储(JSON)、/remote 下的名字、密码(钥匙串)
  RemoteSSHIdentity.swift        iPad 的 Ed25519 密钥、OpenSSH 公钥格式、指纹;错误类型
  RemoteSSHSession.swift         一台主机的 SSH 连接:探测主机公钥、按地址顺序连接、命令、SFTP
  RemoteConnectionManager.swift  连接状态、自动连接、前后台、心跳、命令记录、上传和下载(含文件夹)、远程文件的临时副本、远程删除
ExcalidrawZ/components/RemoteWorkbench/
  RemoteWorkbenchView.swift      工作台根视图、Agent 栏、状态栏
  RemoteWorkbenchState.swift     标签页、显示中的主机集合(持久化)、按主机命名空间的文件树缓存、选中行(主机 + 路径)、远程的上传 / 移动 / 删除 / 下载 / 复制 / 自动刷新
  WorkbenchHostSummary.swift     状态栏的连接汇总
  LocalFileImport.swift          上传前把拖入的、从「文件」App 选的收到暂存目录,重名时改名;文件夹名检查
  WorkbenchSidebar.swift         文件 / 主机两个分段;文件树按主机分段,行的长按菜单、拖放和进度
  WorkbenchCenter.swift          标签栏、文件工具栏、预览区、底部面板
  WorkbenchPreviewModel.swift    文件类型判断、按需读取、Highlightr 封装
  WorkbenchPreviewViews.swift    Markdown / 图片 / PDF / 日志 / 下载等预览视图
  WorkbenchLanguages.swift       文件名 / 扩展名 / 内容 → highlight.js 语法
  WorkbenchCodeTextView.swift    代码查看器(UITextView + 行号栏 + 查找)
  WorkbenchTablePreview.swift    CSV / TSV 解析和表格
  WorkbenchWebPreview.swift      SVG / HTML 的安全渲染
  WorkbenchMediaPreview.swift    音视频和 SFTP 范围读取的资源加载器
  WorkbenchArchive.swift         zip / tar / tar.gz 目录读取和目录树
  WorkbenchPDFView.swift         PDF 预览(PDFKit)
  AddRemoteHostSheet.swift       添加主机和核对指纹
  Agent/                         Agent 栏:控制器(发送、模式、历史)、面板和开始页、对话行、把消息整理成行
  Handoff/                       在远程主机上运行:流程(检查 / 开始)、记录和监控、dsh 的启动脚本和审批插件(DshRemote)、隧道(DshHostBackend)、跨设备审批(HostApprovalInbox)、Claude Code 脚本、界面
  Cloud/                         配对、同步文件夹、云端任务(dsh)
ExcalidrawZ/AIEngine/ChatStore.swift   对话的存储(Core Data),不调模型
ExcalidrawZ/Store/ModelSettings.swift  设置 › 模型:地址、模型、Key,远程主机和云端共用
```


## 已知限制

- **可达性**:只做了普通 TCP 直连(局域网、公网、Tailscale 地址都按普通地址处理)。Cloudflare Access 的 WebSocket 载体、内嵌 Tailscale、跳板机都还没做。
- **后台**:没有接 BGContinuedProcessingTask,进后台时上传和下载会暂停,回到前台后自动接着传。
- **拖放**:拖到其他 App 的文件夹能否被对方收下,取决于对方 App。
- 没有交互式终端、File Provider 扩展;命令记录不持久化。

## 编译与测试

`.github/workflows/remote-workbench-build.yml` 现在只能手动触发(`workflow_dispatch`,可选只跑 iOS、只跑 macOS 或都跑),日常编译和测试在本地 Mac(Xcode 26.3)上做。CI 里给不进 git 的 `Config/Secrets.plist` 放了空的替身,只为能编译。

`swiftui-introspect` 按提交 `9bedf1e` 锁定(只锁版本,不链接):上游已经删掉了 `1.4.0-beta.4` 标签,正式版 1.4.0 / 1.5.0 又没有 ChocofordKit 用到的 iOS 26 版本。

单元测试 `ExcalidrawZTests/RemoteWorkbenchTests.swift`:网络错误文案、Agent 栏宽度。`ExcalidrawZTests/WorkbenchLayoutTests.swift`:按宽度分三种布局、窄窗口打开文件切到「编辑」、关掉最后一个标签回到「浏览」、抽屉在打开文件和离开中等宽度时收起。拖放本身 XCUITest 做不稳,在真机上和「文件」App 分屏手动验证。`ExcalidrawZTests/WorkbenchRemoteAddTests.swift`:远程 + 的目标文件夹、上传重名、远程 `.partial` 路径和续传位置、文件夹上传的顺序(目录在内容之前,跳过符号链接)、上传后的「新」标记、拖动行携带的「主机 + 路径」、拖放落点(行、分段头部、空白处 = 最后一段的根目录)和拖放动作(移动 / 上传 / 主机间复制 / 不允许)。`ExcalidrawZTests/WorkbenchRelayTests.swift`:跨主机拖动 = 复制、同主机 = 移动,传输的「来源 → 目标」和进度文字,SFTP 分片,主机条的名字截断、被挡住的芯片计数和树顶主机。`ExcalidrawZTests/WorkbenchRemoteOpsTests.swift`:远程移动的规则(不能拖进自己、子文件夹、原处)、远程文件夹的拖放动作、不能删根目录和家目录、移动后标签 / 选中 / 展开 / 「新」跟着走、删除后关掉对应标签、文件夹下载清单(目录在前、跳过符号链接和特殊文件、超过上限拒绝)、大文件夹先问、续传跳过已完成的文件、自动刷新的重列判断和间隔、按主机关闭自动刷新。

UI 测试 `ExcalidrawZUITests/RotationUITests.swift` 用共享 scheme `RotationUITests` 跑(主 scheme 只含单元测试):

```sh
xcodebuild test -project ExcalidrawZ.xcodeproj -scheme RotationUITests \
  -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' TEST_TARGET_NAME=ExcalidrawZ
```

`TEST_TARGET_NAME` 要覆盖,因为 UI 测试 target 里写的是 `ExcaliDrawZ`。设置 `TEST_RUNNER_ROTATION_HOLD_SECONDS=120` 时,`testHoldLandscape` 会在横屏停住,可以用 `xcrun simctl io booted screenshot` 截图检查。

