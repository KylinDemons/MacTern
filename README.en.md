<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="assets/logo.png" />
  <img src="assets/logo.png" width="96" height="96" alt="MacTern Logo" />
</picture>

# MacTern

**A native macOS terminal, remote host manager, and network toolkit**

[简体中文](./README.md) | **English (Current)**

Multi-Terminal Workbench · SSH / Mosh / Telnet / Serial · X11 Forwarding · Cross-Platform Host Monitoring & Management · Native Network Utilities

<p>
  <a href="https://github.com/KylinDemons/MacTern/releases"><img src="https://img.shields.io/github/v/release/KylinDemons/MacTern?style=flat-square&color=3186ff&label=Release" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/Version-0.2.0-0f172a?style=flat-square" alt="Version 0.2.0" />
  <img src="https://img.shields.io/badge/Platform-macOS%2014%2B%20Universal-1e293b?style=flat-square" alt="Platform macOS 14+ Universal" />
  <img src="https://img.shields.io/badge/Engine-libghostty--vt%201.0.2-3186ff?style=flat-square" alt="Engine libghostty-vt 1.0.2" />
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20Metal%20%2F%20OpenGL-2563eb?style=flat-square" alt="UI SwiftUI + Metal / OpenGL" />
  <img src="https://img.shields.io/badge/Language-%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87%20%7C%20English-8b5cf6?style=flat-square" alt="Language 简体中文 | English" />
</p>

</div>

> [!IMPORTANT]
> **This project is still in an early stage. Do not use MacTern in production environments yet!**

---

## Highlights

- **Pure Native macOS Experience**: Built natively with SwiftUI and AppKit, supporting Liquid Glass controls on macOS 26 and later. Includes Light / Dark / Follow System appearance modes, 9 accent colors, multi-language support, and full native keyboard shortcuts (`⌘N` / `⌘T` / `⌘D` / `⌃⌘S`).
- **Ghostty Terminal Engine & Full-Stack GPU Rendering**: Powered by `libghostty-vt` with automatic rendering pipeline selection (Metal first on Apple Silicon, OpenGL first on Intel, with seamless fallback to CPU software rendering if GPU backends fail).
- **Multi-Terminal Workbench & Batch Collaboration**: Drag-and-drop split grid layouts (drag to any edge to split horizontally/vertically, drag to the center to swap panes, smoothly resize dividers), with lossless **Detach to New Window** / reattach for individual sessions and **Switch to Separate Window** for the entire workbench. Select target panes for one-click **Broadcast Keys**, run scripts concurrently via the **Batch Commands** composer (`⌘↩`), or upload files in parallel to multiple connected SSH hosts.
- **Four Connection Types**: Manage your **local Mac shell**, **SSH (with Mosh roaming transport)**, **Telnet**, and **Serial (`/dev/cu.*`)** connections in one place. Supports multi-hop jump chains, multiple SSH authentication methods, built-in key generation (including post-quantum hybrid `ML-DSA-44 + Ed25519` keys), and legacy algorithm support for older network devices.
- **Out-of-the-Box Built-in X11 Forwarding**: Bundles `Xvfb`, bitmap fonts, and a native window bridge — no separate XQuartz installation required. Choose between Automatic, Untrusted (`-X`), and Trusted (`-Y`) modes to display remote GUI applications directly as native macOS windows, with Metal / OpenGL / Software rendering switching.
- **Graphical Remote File Manager & Text Editor**: Dual-protocol SFTP / SCP file management with a unified transfer task center (Pause / Resume / Cancel) and packed streaming directory transfers. Includes remote archive compression & extraction, visual file/folder permission editing, owner/group editing, `sudo` privilege elevation, and a remote text editor with syntax highlighting for 9+ language categories.
- **Cross-Platform Host Overview, Real-Time Monitoring & System Operations**: Automatically detects remote **Linux / macOS / Windows** platforms and adapts available features dynamically. Locally monitors CPU / GPU / Apple Neural Engine (ANE) / memory / battery / fans / network traffic and **NVMe & ATA disk S.M.A.R.T.** health. Remotely monitors Linux CPU, memory, disk I/O, GPU, and sensors, alongside integrated **Ports**, **Processes**, **Services (`systemd` / `launchd` / Windows Services)**, **Containers (Docker / Podman)**, and **System Logs** management.
- **Linux Firewall Management**: Inspect firewalld zones, UFW rules, and live nftables rulesets over SSH. Manage runtime and permanent firewalld rules, UFW inbound and outbound rules, and live nftables input rules, with port, protocol, and IPv4/IPv6 address filters.
- **Integrated SPICE Console**: Manage virtual machines remotely on KVM-based platforms such as Proxmox VE, with audio input and output, clipboard sharing, and file sharing.
- **Native Network & System Utilities**: Built-in **LAN Scan**, **Port Scan**, **NAT Type Test**, **iperf3 Speed Test**, **IPv4/IPv6 Subnet Calculator & ULA Generator**, **MAC Address Analysis**, **File Checksum**, and **Docker Compose Converter**.
- **Secure Credential Storage**: Supports **macOS Keychain**, a **local Encrypted Vault**, and plaintext storage modes with atomic, safe migration between modes.

---

## Interface Overview

[![MacTern main window and Terminal Workbench, SSH file browser and editor, monitor, services and containers, local monitor, utilities, and accent color showcase](assets/screenshots/interface-overview-en.webp)](assets/screenshots/interface-overview-en.webp)

---

## Quick Start

MacTern requires **macOS 14.0 (Sonoma) or later** and natively supports both **Apple Silicon (`arm64`)** and **Intel (`x86_64`)** architectures (Universal 2).

### Option 1: Download from GitHub Releases
Download the latest release package from [**GitHub Releases**](https://github.com/KylinDemons/MacTern/releases), extract or mount the archive, and drag `MacTern.app` into `/Applications`.

> **First-Launch Security & Permission Notes**
> - **macOS Gatekeeper Notice**: Current downloadable builds of MacTern are not yet notarized by Apple (Apple notarization may be added as the project matures), so macOS may display a security warning on first launch. If macOS states that the developer cannot be verified or cannot check the app for malicious software, verify that the package came from this repository's GitHub Releases, then open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**. Alternatively, run in Terminal:
>   ```bash
>   xattr -cr "/Applications/MacTern.app"
>   ```
> - **Local Network Permission**: On macOS 15 and later, the system may prompt for permission the first time MacTern accesses the local network. You can check its status under **Settings → System Permissions**. macOS 14 does not require this permission.

### Option 2: Build from Source
The default source build uses **Xcode 27** with the **macOS 27 SDK**. The minimum supported deployment target is **macOS 14.0**.

```bash
git clone https://github.com/KylinDemons/MacTern.git
cd MacTern

xcodebuild -project MacTern.xcodeproj -scheme MacTern -configuration Debug -destination 'platform=macOS' build
```
Once built, run directly from Xcode (`⌘R`) or launch `Build/Products/Debug/MacTern.app` in place from Xcode's default `DerivedData` directory.

---

## License, Upstream Credits & Citation

### 1. Copyright & Citation
**MacTern** (`Copyright (C) 2026 KylinDemons`) is developed and maintained by [@KylinDemons](https://github.com/KylinDemons).

- You can inspect the full license texts of all bundled open-source components anytime inside the app under **Settings → About → Copyright Notices**.

#### Citation (BibTeX)
```bibtex
@software{kylindemons_mactern_2026,
  author       = {KylinDemons},
  title        = {{MacTern: A Native macOS Terminal, Remote Host Manager, and Network Toolkit}},
  year         = {2026},
  version      = {0.2.0},
  url          = {https://github.com/KylinDemons/MacTern}
}
```

---

### 2. Upstream Credits

MacTern integrates the following open-source projects for terminal emulation, remote connections, X11 forwarding, bandwidth testing, file icons, and related capabilities:

1. **Ghostty** (`libghostty-vt 1.0.2`) — `MIT License` (Core terminal emulation engine)
2. **Ghostty Terminal Themes** (`Ghostty 1.4.0 (86a776d)`) — `MIT, Apache 2.0, CC0 1.0` (Built-in terminal color themes, derived from `iTerm2-Color-Schemes`)
3. **OpenSSH** (`10.6p2`) — `BSD License` (SSH, SCP, SFTP, and `ssh-keygen` tools)
4. **LibreSSL** (`4.4.1`) — `ISC, OpenSSL / SSLeay` (Statically linked cryptography library for OpenSSH)
5. **Mosh** (`1.4.0`) — `GPL 3.0` (Mobile roaming shell client)
6. **Protocol Buffers** (`36.2`) — `BSD 3-Clause, MIT (utf8_range)` (Statically linked serialization library for Mosh)
7. **Abseil** (`20260817.0`) — `Apache 2.0` (C++ foundation library for Protocol Buffers and Mosh)
8. **iperf3** (`3.22.1`) — `BSD 3-Clause, MIT, NCSA` (Network bandwidth testing tool)
9. **X.Org X11** (`XQuartz 2.8.6`) — `MIT / X11, BSD, Public Domain` (X11 forwarding `Xvfb` display server, tools, libraries, and bitmap fonts)
10. **FreeType** (`XQuartz 2.8.6`) — `FreeType License` (X11 font rendering engine)
11. **Yams** (`6.3.0`) — `MIT License` (YAML parser for the Docker Compose converter, including `libyaml`)
12. **Atom File Icons** (`d2ead27`) — `MIT, ISC, SIL OFL 1.1` (Remote file browser icons and icon fonts)
13. **TinySHA3** — `MIT License` (`SHA3-256` implementation for File Checksum)
14. **BLAKE2** — `CC0 1.0 / OpenSSL / Apache 2.0` (`BLAKE2s` / `BLAKE2sp` implementation for File Checksum)

---

### 3. Feedback & Contributing

Bug reports, feature suggestions, and new utility requests are welcome via [**Issues**](https://github.com/KylinDemons/MacTern/issues), and code contributions via [**Pull Requests**](https://github.com/KylinDemons/MacTern/pulls) are always appreciated!

If you enjoy using MacTern, consider sponsoring the developer to help bring improvements such as Apple notarization to the project sooner.

---

## Disclaimer

1. **MacTern** is a purely local native macOS desktop application with no cloud accounts, usage analytics, or third-party telemetry. All host profiles, SSH host key fingerprints, and connection credentials are stored exclusively on the user's local device.
2. Built-in **LAN Scan**, **Port Scan**, SNMP device discovery, **iperf3 Speed Test**, and remote host management features must only be used on networks, servers, and test environments that you are legally authorized to access and administer. Unauthorized scanning or probing is strictly prohibited.
3. For daily use, prefer **macOS Keychain** or the **MacTern Encrypted Vault** (ideally with Touch ID enabled) to store credentials, and never use plaintext storage on shared or untrusted machines. Remote power actions (Suspend / Restart / Shut Down), `sudo` privilege elevation, file deletion, and recursive permission/ownership changes act directly on the target host — always double-check before executing them.
4. Any repackaging or redistribution based on this project or its bundled components must comply with the respective open-source licenses of all upstream components.
5. This project is under active development and assumes no liability for any consequences resulting from use of this software. Because command outputs vary across Linux distributions, embedded firmware, macOS, and Windows versions, some features may have limitations; please report compatibility issues via Issues.
