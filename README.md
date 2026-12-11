# SubManager

A lightweight, native macOS SwiftUI app (~855 KB binary, zero third-party dependencies) for inspecting and managing Base64 proxy subscription files over SSH.

## Features

- **SSH-native (zero server daemon required):** Connects directly via macOS `/usr/bin/ssh` using either an **SSH private key** (with file picker, defaults to `~/.ssh/id_ed25519`) or **Password** auth.
- **Server Status Dashboard:**
  - Live public **IP**, **ISP / ASN**, **IP Type** (Residential / Hosting / Mobile), and **Location**
  - **Reverse DNS (`PTR`) Lookup** with live resolver switching (`1.1.1.1` / `8.8.8.8`)
  - **Monthly Traffic (`vnstat` / `Subscription-Userinfo`)** progress bar (`(up + down) / total`)
- **Per-Target Node Cards:**
  - Automatically groups subscription entries by target landing IP (by parsing Xray outbounds)
  - Shows live resolved **IP**, **ISP**, **IP Type**, and **Location** for each landing node
  - Read-only **Enabled Protocol** indicators (`Hysteria2`, `VLESS`)
  - Protocol switcher (`hysteria2` / `vless`) to edit each entry's **display name** or underlying **Base URI**, or delete entries
- **Safe Apply:** Automatically creates a `.bak` backup on the server and atomically replaces the Base64 subscription file.
- **Not planning on Releases**

## Requirements

- macOS 14.0+ (Apple Silicon; edit `-target` in `build.sh` for Intel Macs)
- Xcode Command Line Tools (`swiftc`)

## Build & Run

```bash
chmod +x build.sh
./build.sh
open SubManager.app
```

## License

MIT
