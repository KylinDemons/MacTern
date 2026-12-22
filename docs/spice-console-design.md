# MacTern 原生 SPICE 控制台设计

## 首版体验

用户在 Proxmox VE 的虚拟机页面选择「控制台 → SPICE」，下载 `.vv`，然后用 Finder 的「打开方式 → MacTern」或 MacTern 的「文件 → 打开 SPICE 控制台…」打开。MacTern 随即建连，每次打开创建一个独立的原生窗口。Finder 可以由用户设为默认打开方式。窗口标题取文件中的 `title`，缺省时显示「SPICE 控制台」。

首版交付单屏画面、等比缩放、原生全屏、键鼠与滚轮、释放输入和断开连接。窗口内显示正在连接或连接状态。若连接已断开，则保留窗口和可操作的错误提示，并提供打开新文件的入口。静态缩放是首版行为，来宾自动调整分辨率、剪贴板、音频、USB、多显示器和 PVE 账号接入安排在后续版本。

## 应用结构

| 组件 | 职责 |
| --- | --- |
| 应用入口 | 在现有 `UpdateInfo.plist` 中声明导入的 `.vv` 类型及 Viewer 角色。现有 `MacTernApplicationDelegate` 统一接收 Finder 的打开事件，文件菜单使用 `NSOpenPanel` 并调用同一入口。用独立的会话管理器处理启动时到达的文件事件，避免依赖主窗口 `onAppear` 才能接收文件。 |
| `.vv` 读取 | 建议放在 `MacTern/SPICE`。基于 GLib `GKeyFile` 读取 `[virt-viewer]`，沿用其 `\n` 等转义语义。校验 `type=spice`、端口、代理 URL 与 TLS 所需字段。按首版支持的字段映射到会话选项，未知显示选项可忽略。 |
| SPICE 会话 | 复用 `CocoaSpiceNoUsb` 与 `spice-client-glib`。在 CocoaSpice 桥接层补齐代理、PEM CA 和证书主题设置。进程共享 SPICE 工作线程，由每个控制台持有自己的连接。把连接和通道状态转发到主线程，断开时释放对应资源并丢弃迟到的回调。 |
| 原生窗口 | 参考 `RemoteTextEditorWindows` 管理独立 AppKit 窗口。CocoaSpice 的 Metal 渲染器处理画面和远程光标，AppKit `NSView` 处理键鼠输入与焦点。按等比绘制区域换算鼠标坐标，窗口失焦时清理已按下的键和按钮。关闭控制台断开对应会话，退出 MacTern 时关闭全部 SPICE 会话。 |

[Apple 文件类型声明](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundledocumenttypes) · [Remote Viewer 文件格式](https://manpages.debian.org/unstable/virt-viewer/remote-viewer.1.en.html#CONNECTION_FILE) · [CocoaSpice](https://github.com/utmapp/CocoaSpice) · [SpiceMac 的 PVE 适配](https://github.com/Ching367436/spice-mac/blob/main/ThirdParty/CocoaSpice/FORK-NOTES.md)

## PVE 连接与信任

1. 读取 `.vv` 后立即建连。PVE 用 `host` 承载代理路由票据。SPICE 库向 `proxy` 指定的地址发送 HTTP CONNECT，使用原始 `host` 与 `tls-port` 作为目标。PVE 的默认代理入口是 TCP 3128，实际连接以文件里的代理地址为准。
2. 通过代理后，用文件中的 PEM `ca` 验证 SPICE 服务端证书链，并匹配 `host-subject`。证书信任作用域限定在当前会话。根据库返回的错误识别证书失败、代理不可达与会话认证失败。代理拒绝或认证失败时提示重新下载 `.vv`，因为这些错误也可能由其他原因引起，提示不应断言一定过期。
3. `password` 和 PVE 代理目标作为会话机密处理，只保留在内存中的连接上下文中。日志和窗口标题只使用经筛选的状态与显示信息。建议首版保留用户从 Finder 或文件菜单选中的原文件，即使含 `delete-this-file=1`，并在发布说明标明这一行为。
4. 断线重连以新 `.vv` 为入口。PVE 源码把首次建连所用密码设为 30 秒后过期。后续若接 PVE API，应在用户点击连接时申请新配置，并独立处理 PVE Web API 证书信任与 `VM.Console` 权限。

[PVE 生成 `.vv` 的源码](https://github.com/proxmox/pve-access-control/blob/master/src/PVE/AccessControl.pm) · [PVE SPICE 代理文档](https://github.com/proxmox/pve-docs/blob/master/spiceproxy.adoc) · [PVE `spiceproxy` API 源码](https://github.com/proxmox/qemu-server/blob/master/src/PVE/API2/Qemu.pm)

## 实施顺序和验收

| 阶段 | 实施内容 | 验收 |
| --- | --- | --- |
| 1. 原型与连接 | 固定 CocoaSpice、SPICE 客户端库及依赖版本，在 Apple Silicon 上构建，接入最小会话窗口。准备一台运行中、显示设为 SPICE/QXL 的测试 VM，优先用 Linux 安装镜像或桌面来宾。 | 用 PVE 新下载的 `.vv` 走实际代理并显示第一帧。新票据成功，过期票据被拒，错误 CA 和错误证书主题均无法建立会话。对比用 `remote-viewer` 打开的同一台 VM，每次重新领取票据。 |
| 2. 产品入口与输入 | 接入文件菜单与 Finder，完成会话状态、错误提示、键鼠、全屏与资源清理。 | 覆盖 Finder 冷启动打开、运行中打开、多个控制台、关闭单个窗口与应用退出。验证滚轮、修饰键、失焦复位和不同缩放下的指针位置。通过无真实票据的样例覆盖格式错误、端口、代理字段和 PEM 转义。 |
| 3. 普遍可用的 DMG | 参考现有 `Vendor/X11` 方式，用固定版本和可重建脚本生成本地运行时。将 `arm64` 与 `x86_64` 的依赖及媒体插件按实际启用范围嵌入 bundle，核查许可证与对应源码分发要求。 | 对每个内嵌 Mach-O 验证架构、最低系统版本和 `@rpath` 依赖，确认发行包无需本机包管理器。覆盖 ad hoc 与 Developer ID 签名流程，至少实测 Apple Silicon、Intel 与 macOS 14 兼容性，执行 DMG 与 Sparkle 更新验证。 |

SPICE 依赖需要单独构建和打包。Swift Package 提供 CocoaSpice 源码，`spice-client-glib`、GLib、GStreamer 等原生依赖由 Xcode 集成。SpiceMac 的 Apple Silicon 构建适合参考连接参数与渲染流程。MacTern 的正式发行目标仍为 macOS 14+ 和 Universal 2。开发与界面验证继续使用共享 scheme、默认 DerivedData 里的 `Build/Products/Debug/MacTern.app` 和现有 bundle ID。

[CocoaSpice 依赖说明](https://github.com/utmapp/CocoaSpice#usage) · [SpiceMac 构建与分发](https://github.com/Ching367436/spice-mac#readme) · [MacTern 构建约定](../AGENTS.md) · [MacTern DMG 脚本](../scripts/package-dmg.sh)

## 测试环境预检

- 系统 VPN 可到达用户提供的 PVE。管理端 `8006` 返回 HTTP 200，SPICE 代理 `3128` TCP 建连成功。
- 系统信任库无法验证 PVE 管理端的证书链。此次清单检查在用户指定的 VPN 路由内读取管理端公钥，并用该公钥约束后续 API 请求。这个临时检查与产品内的 SPICE 服务端证书验证是两条独立路径。
- 已认证读取 PVE 版本 `9.3.1`，VM 清单当时没有返回 QEMU 虚拟机。因此还没有从该主机取得真实 `.vv`，代理 CONNECT、SPICE TLS、首帧和键鼠输入均待第一阶段验证。

## 第一阶段实测

- 在测试 PVE 创建并启动 VM 100 `mactern-spice-bios`，使用 SeaBIOS、QXL 和 512 MiB 内存。随后挂载 Tiny Core Linux 17.1 Live ISO 测试图形键鼠。虚拟机没有系统盘，Linux 从 ISO 启动。
- Apple Silicon 原型在 MacTern 的原位 Debug 构建中运行。实现复用了固定版本的 SpiceMac `VVConfig` Swift 解析器和 CocoaSpice 的 Metal 画面及输入接口。使用实际会话验证了引导菜单、Linux 桌面、移动来宾指针、点击打开终端，以及通过键盘执行 `echo mactern`。输入测试通过临时 AppKit 探针调用控制台自己的按键、移动和点击处理路径。
- 通过现有系统 VPN 直接连接远端 `3128` 时，独立探测与 MacTern 都在 TLS 握手处失败。TCP 建连成功，CONNECT 收到 `HTTP/1.1 200 Connection Established`，接着 TLS 客户端报告 `WRONG_VERSION_NUMBER`。使用同一 VPN 上的 SSH 本机端口转发连接 PVE 的 `127.0.0.1:3128` 后，真实代理返回 `HTTP/1.0 200 OK`，TLS 证书链和主题校验通过。
- 错误 CA 和错误 `host-subject` 分别触发 MacTern 的 TLS 错误。超过有效期的票据由真实 PVE 代理返回 `401 invalid ticket`，MacTern 显示代理连接失败并提示使用新 `.vv`。
- 移除临时输入探针后，使用 PVE API 指定 `127.0.0.1` 为代理并打开原样返回的 `.vv`，再次看到 Linux 的 1024 × 768 画面。共享 scheme 构建通过，原位 Debug 应用通过严格签名检查。正式 DMG、Intel、macOS 14 和当前 VPN 路径直接连接 `3128` 仍需单独验证。

## 第二阶段入口与 VPN 复测

- 在 Loon for Mac 0.6.0（1030）的系统 VPN 路径上，PVE 侧抓包看到同端口的 `HEAD`，没有看到同时测试的两次 `CONNECT`。远端 `HEAD` 返回 PVE 的 `501`；客户端的 `CONNECT` 在到达 PVE 之前收到另一份 `HTTP/1.1 200 Connection Established`。同一无效票据在 PVE 本机得到 `HTTP/1.0 401 invalid ticket`。因此直连故障发生在 VPN 路径的 CONNECT 处理，早于 SPICE 证书校验。
- PVE 的 VPN IPv4、IPv6 和 MagicDNS 名称都复现了同样的结果。Loon CLI 的预匹配对该端口的 TCP 和 HTTP 均显示 `DIRECT`，现有规则仍未使 CONNECT 透传。更窄的单主机节点规则通过语法验证，但活动配置权限关闭，实际转发效果待测。
- Debug 运行时安装后注册 `.vv` Viewer。通过 macOS 默认应用关联冷启动 MacTern，随后在同一进程再次打开另一份新票据。两次均收到 VM 100 的 1024 × 768 画面。通过 AppKit 探针执行文件菜单项，确认原生选档面板显示。入口使用同一 `SPICEConsole.open` 路径。
- 入口成功项使用 PVE 下发的 `.vv` 与仅监听回环的临时 SSH 转发，以独立验证应用行为。VPN 未配置变化，VM 100 继续从 Live ISO 运行。
