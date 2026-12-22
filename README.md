<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="assets/logo.png" />
  <img src="assets/logo.png" width="96" height="96" alt="MacTern Logo" />
</picture>

# MacTern

**适用于 macOS 的原生终端、远程主机管理与网络工具箱**

**简体中文 (当前)** | [English](./README.en.md)

多终端工作台 · SSH / Mosh / Telnet / 串口支持 · X11 转发 · 跨平台主机监控与管理 · 多款原生网络工具 

<p>
  <a href="https://github.com/KylinDemons/MacTern/releases"><img src="https://img.shields.io/github/v/release/KylinDemons/MacTern?style=flat-square&color=3186ff&label=Release" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/Version-0.2.1-0f172a?style=flat-square" alt="Version 0.2.1" />
  <img src="https://img.shields.io/badge/Platform-macOS%2014%2B%20Universal-1e293b?style=flat-square" alt="Platform macOS 14+ Universal" />
  <img src="https://img.shields.io/badge/Engine-libghostty--vt%201.0.2-3186ff?style=flat-square" alt="Engine libghostty-vt 1.0.2" />
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20Metal%20%2F%20OpenGL-2563eb?style=flat-square" alt="UI SwiftUI + Metal / OpenGL" />
  <img src="https://img.shields.io/badge/Language-%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87%20%7C%20English-8b5cf6?style=flat-square" alt="Language 简体中文 | English" />
</p>

</div>

> [!IMPORTANT]
> **本项目还处于早期阶段，请勿立即将 MacTern 用于生产环境！**
---

## 亮点
- **纯原生 macOS 应用体验**：基于 SwiftUI + AppKit 原生打造，在 macOS 26 及以上版本支持液态玻璃控件。支持浅色 / 深色 / 跟随系统外观与 9 种强调色、多语言，以及全套原生快捷键（`⌘N` / `⌘T` / `⌘D` / `⌃⌘S`）。
- **Ghostty 原生终端内核与全栈 GPU 渲染**：基于 `libghostty-vt` 构建的终端引擎，自动择优渲染管线（Apple Silicon 优先 Metal、Intel 优先 OpenGL，GPU 异常时自动降级为 CPU 软件渲染）。
- **多终端工作台与批量协同**：支持自由拖拽网格布局（拖至边沿任意上下左右拆分、拖至中心互换窗格、拖拽分割线无级调比），支持单会话**分离到独立窗口**或无损回嵌、整套工作台**切换到独立窗口**。勾选目标窗格即可一键开启**输入广播**、通过**批量命令**编辑器（`⌘↩`）并发下发脚本，或向多台已连接 SSH 主机并行上传文件。
- **四类连接支持**：一站式管理 **Mac 本地 Shell**、**SSH（支持 Mosh 漫游传输）**、**Telnet** 与 **串口（`/dev/cu.*`）**。支持多跳跳板机链、多种 SSH 认证方式、内置多种密钥（含 `ML-DSA-44 + Ed25519` 后量子混合密钥）及老旧网络设备算法支持。
- **开箱即用的内置 X11 转发**：自带 `Xvfb`、位图字体及窗口桥接器，无需在系统另行安装 XQuartz，即可直接选择自动 / 非受信任（`-X`）/ 受信任（`-Y`）三种模式，将远程 GUI 应用直接渲染为原生 macOS 窗口，并同样支持 Metal / OpenGL / 软件渲染切换。
- **图形化远程文件管理与文本编辑器**：支持 SFTP / SCP 双协议文件管理，具有“暂停/恢复/取消”的统一传输任务中心，支持目录打包流式传输。内置远程压缩与解压、可视化的文件（夹）权限修改、所有者/组修改、sudo 管理员提权，以及支持 9+ 类语法高亮的远程文本编辑器。
- **跨平台主机概览、实时监控与系统运维**：自动识别远程 **Linux / macOS / Windows** 平台并动态显示可用功能。本地 Mac 可实时监测 CPU / GPU / ANE 神经网络引擎 / 内存 / 电池 / 风扇 / 网络流量及 **NVMe & ATA 磁盘 S.M.A.R.T.** 健康度。远程 Linux 支持 CPU、内存、磁盘 I/O、GPU及传感器信息监控，并集成**端口**、**进程**、**服务（systemd / launchd / Windows Services）**、**容器（Docker / Podman）**与**系统日志**管理。
- **Linux 防火墙管理**：连接 SSH 主机后，可查看并管理 firewalld 区域的运行时与永久规则、UFW 入站与出站规则，以及 nftables 的运行中规则集。支持按端口、协议和 IPv4/IPv6 网段添加规则。
- **集成 SPICE 控制台**：具备 SPICE 远程连接能力，方便 Proxmox VE 等基于 KVM 的虚拟化平台虚拟机的远程管理，支持远程声音输入输出、剪贴板共享、文件共享。
- **多款原生网络与系统效率工具箱**：内置**局域网扫描**、**端口扫描**、**NAT 类型检测**、**iperf3 测速**、**IPv4/IPv6 子网计算与 ULA 生成器**、**MAC 地址分析**、**文件校验**与 **Docker Compose 双向转换器**。
- **凭据安全存储**：提供 **macOS 钥匙串**、**本地加密保险库**和明文三种存储模式及原子安全迁移。

---

## 界面一览

[![MacTern 主界面与终端工作台，SSH 文件浏览与编辑、监控、服务和容器，本机监控、工具及外观强调色拼图](assets/screenshots/interface-overview.webp)](assets/screenshots/interface-overview.webp)

---

## 快速开始

MacTern 适用于 **macOS 14.0（Sonoma）及以上版本**，原生支持 **Apple Silicon (`arm64`)** 与 **Intel (`x86_64`)** 双架构（Universal 2）。

### 方式一：从 GitHub Releases 下载
前往 [**GitHub Releases**](https://github.com/KylinDemons/MacTern/releases) 下载最新发布包，解压或挂载镜像后将 `MacTern.app` 拖入 `/Applications` 即可使用。

> **首次打开系统安全与权限提示**
> - **macOS Gatekeeper 须知**：MacTern 现阶段提供下载的版本尚未经过 Apple 公证（后续视项目发展情况进行 Apple 公证），首次打开时可能出现 macOS 安全提示。如果系统提示无法验证开发者，或提示 Apple 无法检查此 App 是否包含恶意软件，请确认安装包来自本项目的 GitHub Releases，然后前往 「**系统设置** → **隐私与安全性**」，向下滚动并点击 「**仍要打开**」。或在终端执行：
>   ```bash
>   xattr -cr "/Applications/MacTern.app"
>   ```
> - **本地网络权限**：在 macOS 15 及以上，首次访问局域网时系统可能请求授权，可在 **设置 → 系统权限** 查看状态。macOS 14 无需此项授权。

### 方式二：从源码编译构建
本项目默认源码构建使用的是包含 **macOS 27 SDK** 的 **Xcode 27**。应用的最低运行版本是 **macOS 14.0**。

```bash
git clone https://github.com/KylinDemons/MacTern.git
cd MacTern

xcodebuild -project MacTern.xcodeproj -scheme MacTern -configuration Debug -destination 'platform=macOS' build
```
构建完成后，直接在 Xcode 中运行（`⌘R`），或直接启动 Xcode 默认 `DerivedData` 下 `Build/Products/Debug/MacTern.app`。

---

## 开源许可、上游组件与引用

### 1. 项目版权与引用格式
**MacTern**（`Copyright (C) 2026 KylinDemons`）由 [@KylinDemons](https://github.com/KylinDemons) 开发与维护。

- 应用内随时可通过 **设置 → 关于 → 版权声明** 查阅全部内置开源组件完整许可文本。

#### 引用格式 (BibTeX)
```bibtex
@software{kylindemons_mactern_2026,
  author       = {KylinDemons},
  title        = {{MacTern: A Native macOS Terminal, Remote Host Manager, and Network Toolkit}},
  year         = {2026},
  version      = {0.2.1},
  url          = {https://github.com/KylinDemons/MacTern}
}
```

---

### 2. 上游开源项目与致谢

MacTern 集成了以下优秀开源项目用于终端模拟、远程连接、X11 转发、带宽测速、文件图标等功能：

1. **Ghostty** (`libghostty-vt 1.0.2`) — `MIT License`（核心终端引擎）
2. **Ghostty Terminal Themes** (`Ghostty 1.4.0 (86a776d)`) — `MIT, Apache 2.0, CC0 1.0`（内置终端配色方案，源自 `iTerm2-Color-Schemes`）
3. **OpenSSH** (`10.6p2`) — `BSD License`（SSH、SCP、SFTP 与 `ssh-keygen` 工具集）
4. **LibreSSL** (`4.4.1`) — `ISC, OpenSSL / SSLeay`（OpenSSH 静态链接的密码学库）
5. **Mosh** (`1.4.0`) — `GPL 3.0`（移动漫游 Shell 客户端）
6. **Protocol Buffers** (`36.2`) — `BSD 3-Clause, MIT (utf8_range)`（Mosh 静态序列化依赖库）
7. **Abseil** (`20260817.0`) — `Apache 2.0`（Protocol Buffers 与 Mosh C++ 基础库）
8. **iperf3** (`3.22.1`) — `BSD 3-Clause, MIT, NCSA`（网络带宽测速工具）
9. **X.Org X11** (`XQuartz 2.8.6`) — `MIT / X11, BSD, Public Domain`（X11 转发 `Xvfb` 显示服务、工具集、库与位图字体）
10. **FreeType** (`XQuartz 2.8.6`) — `FreeType License`（X11 字体渲染引擎）
11. **Yams** (`6.3.0`) — `MIT License`（Docker Compose 转换器使用的 YAML 解析库，含 `libyaml`）
12. **Atom File Icons** (`d2ead27`) — `MIT, ISC, SIL OFL 1.1`（远程文件浏览器扩展图标与字体资源）
13. **TinySHA3** — `MIT License`（文件校验工具 `SHA3-256` 算法实现）
14. **BLAKE2** — `CC0 1.0 / OpenSSL / Apache 2.0`（文件校验工具 `BLAKE2s` / `BLAKE2sp` 算法实现）

---

### 3. 反馈与参与贡献

欢迎通过 [**Issues**](https://github.com/KylinDemons/MacTern/issues) 提交缺陷报告、功能建议或新工具需求，也欢迎提交 [**Pull Requests**](https://github.com/KylinDemons/MacTern/pulls) 共同完善 MacTern！

如果喜欢本项目，可以考虑赞助开发者来帮助加速更多功能的落地，例如 Apple 公证。

---

## 免责声明

1. **MacTern** 为纯本地运行的原生 macOS 桌面应用，不包含任何云端账号系统、行为统计或第三方遥测上报。所有主机连接配置、SSH 主机公钥指纹与连接凭据均仅保存于用户本地设备。
2. 内置的**局域网扫描**、**端口扫描**、SNMP 设备识别、**iperf3 测速**及远程主机管理能力仅限用于用户拥有合法访问与管理权限的自有网络、服务器及测试环境，严禁用于未经授权的网络扫描或探测行为。
3. 日常请优先选用 **macOS 钥匙串** 或 **MacTern 加密保险库**（建议开启 Touch ID）存储口令信息，切勿在多人共享或不受信任环境中开启明文存储。远程电源控制（挂起 / 重启 / 关机）、sudo 管理员提权、文件删除与递归权限/属主变更将直接作用于目标主机，执行前请务必仔细核对。
4. 任何基于本项目产物或组件进行的二次打包与再分发，均须严格遵守各上游组件的开源许可条款。
5. 本项目当前处于积极演进阶段，不对使用本软件造成的任何后果承担责任。由于不同 Linux 发行版、嵌入式固件、macOS 与 Windows 版本的命令输出存在差异，部分功能可能有限制，欢迎随时通过 Issues 反馈协助适配。
