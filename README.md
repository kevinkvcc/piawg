<p align="center">
  <img src="assets/piawg-icon.png" alt="PiAWG Logo" width="128" height="128" />
</p>

<h1 align="center">PiAWG</h1>

<p align="center">
  <strong>Zero-config AmneziaWG VPN server in Docker with a PiVPN-style CLI.</strong>
</p>

<p align="center">
  DPI obfuscation (AWG 2.0 / 3.1) · Traffic stats &amp; live monitor · QR codes · Travel-router ready · No kernel module required
</p>

<p align="center">
  <a href="https://github.com/kevinkvcc/piawg/releases/latest"><img src="https://img.shields.io/github/v/release/kevinkvcc/piawg" alt="Latest Release" height="20" /></a>
  <a href="https://github.com/kevinkvcc/piawg/actions/workflows/docker-publish.yml"><img src="https://img.shields.io/github/actions/workflow/status/kevinkvcc/piawg/docker-publish.yml?label=build" alt="Docker Build" height="20" /></a>
  <img src="https://img.shields.io/badge/arch-amd64%20%7C%20arm64-blue" alt="Architectures: amd64 | arm64" height="20" />
  <a href="https://github.com/kevinkvcc/piawg/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="License: MIT" height="20" /></a>
</p>

---

## Features

PiAWG packages an AmneziaWG VPN server and a friendly PiVPN-style CLI into a single multi-arch Docker image (`amd64` + `arm64`). It runs completely in userspace with no host kernel modules or privileged mode required—just `NET_ADMIN` and `/dev/net/tun`.

- **Built-in Traffic Stats & Live Monitor (`piawg -stat`)**: Track per-client and server-wide usage from 24 hours to all-time, view Daily / Weekly / Monthly / Yearly terminal graphs, and watch live 1-second bandwidth in your terminal.
- **Unified Single-Dash CLI**: Clean, consistent single-dash commands and flags across all 15 commands (see [Upgrading from v1.6 to v1.7](#upgrading-from-v16-to-v17)).
- **Zero-Config Startup**: Automatically creates keys, Pure AmneziaWG `2.0` obfuscation parameters, and server config on first start—no manual file editing required.
- **Obfuscation Profiles (`piawg -obfs`)**: Defaults to `2.0` (compatible with official AmneziaWG apps and UniFi Travel Router firmware `6.6.123+`), with one-command switching to `3.1` (stronger anti-DPI) or parameter rotation, plus built-in TCP MSS clamping to prevent hanging websites on hotel Wi-Fi and LTE.
- **Automatic IPv6 Leak Protection**: Prevents IPv6 leaks on dual-stack networks by default with instant IPv4 fallback, while supporting `-ipv4` client profiles for strict routers.
- **Home-Lab Ready**: Works out of the box on Docker Compose, Raspberry Pi, Synology DSM, and Unraid (`Bridge`, `Host`, and `Custom` `br0` / `macvlan` / `ipvlan` networks).

---

## Quick Start & Deployment

### Docker Compose (Linux & Raspberry Pi)

1. Copy [docker-compose.yml](docker-compose.yml) and [docker/.env.example](docker/.env.example) (or clone this repo):

```bash
cp docker/.env.example .env
```

<details>
<summary>Ready-to-paste <code>docker-compose.yml</code> (for Portainer / Dockge / quick copy-paste)</summary>

```yaml
services:
  piawg:
    image: ghcr.io/kevinkvcc/piawg:latest
    # Uncomment 'build: .' if you want to build locally from source instead of pulling the prebuilt image
    # build: .
    container_name: piawg
    init: true
    restart: unless-stopped
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun:/dev/net/tun
    sysctls:
      - net.ipv4.ip_forward=1
      - net.ipv6.conf.all.forwarding=1
    ports:
      - "${PIAWG_PORT:-443}:${PIAWG_PORT:-443}/udp"
    volumes:
      - ./data:/etc/amnezia/amneziawg
    environment:
      - TZ=${TZ:-UTC}
      - PIAWG_HOST=${PIAWG_HOST:?Please set PIAWG_HOST (your DDNS domain or public IP)}
      - PIAWG_PORT=${PIAWG_PORT:-443}
      # Optional: public UDP port written to client Endpoint (defaults to PIAWG_PORT; useful for Unraid bridge or asymmetric port forwarding)
      - PIAWG_ENDPOINT_PORT=${PIAWG_ENDPOINT_PORT:-}
      - PIAWG_DNS1=${PIAWG_DNS1:-1.1.1.1}
      - PIAWG_DNS2=${PIAWG_DNS2:-}
      - PIAWG_SUBNET=${PIAWG_SUBNET:-10.8.1}
      - PIAWG_MTU=${PIAWG_MTU:-1280}
      - PIAWG_ALLOWED_IPS=${PIAWG_ALLOWED_IPS:-0.0.0.0/0}
      - PIAWG_KEEPALIVE=${PIAWG_KEEPALIVE:-25}
      - PIAWG_USE_PSK=${PIAWG_USE_PSK:-1}
      # Automatic IPv6 leak prevention (1=auto-probe & enable, 0=disable)
      - PIAWG_IPV6_BLOCK=${PIAWG_IPV6_BLOCK:-1}
      # Optional: comma-separated LAN CIDRs to bypass NAT (e.g. 192.168.1.0/24)
      - PIAWG_LAN_BYPASS=${PIAWG_LAN_BYPASS:-}
      # Optional: override auto-detected egress interface for NAT (mainly for multi-NIC host mode)
      - PIAWG_EGRESS_DEV=${PIAWG_EGRESS_DEV:-}
```

</details>

2. Edit `.env` and set **`PIAWG_HOST`** to your public DDNS domain or static IP, then forward **`PIAWG_PORT` (UDP)** on your router.

3. Start the container:

```bash
docker compose up -d
```

4. Check diagnostics and create your first client:

```bash
docker exec -it piawg piawg -d
docker exec -it piawg piawg -a
```

5. Connect your device:
   - Install the official **AmneziaWG** app (iOS, Android, Windows, or macOS).
   - Scan the QR code in your terminal (`docker exec -it piawg piawg -qr <name>`) or import `./data/configs/<name>.conf`.

> **First-Time Profile Prompt:** On a brand-new install (0 clients), running `piawg -a` interactively asks once whether to stay on default **`2.0`** (press Enter) or switch to **`3.1`**. Non-interactive commands (`-y`) keep the current profile automatically.

### Platform & Network Modes

- **Raspberry Pi:** Pulls the native `arm64` image automatically—no host WireGuard or AmneziaWG kernel module needed.
- **Unraid:** Install directly from **Community Applications** by searching **`PiAWG`**. Works out of the box on `Bridge`, `Host`, and `Custom` (`br0` / `macvlan` / `ipvlan`) networks.
- **Network Mode Port Forwarding:**
  - **`Bridge` (default):** Use `docker-compose.yml` as-is and forward UDP `PIAWG_PORT` on your router to the **host IP**.
  - **`Host`:** Set `network_mode: host`, remove `ports:` and `sysctls:`, and forward UDP `PIAWG_PORT` to the **host IP**.
  - **`Custom` (`br0` / `macvlan` / `ipvlan`):** Give the container a dedicated LAN IP, remove `ports:`, and forward UDP `PIAWG_PORT` to the **container IP**.

### Updating

```bash
docker compose pull && docker compose up -d
```

Your server config, keys, client profiles, and traffic history live in `./data` (`/etc/amnezia/amneziawg`) and are preserved automatically across updates. Connected clients reconnect on their own.

### Environment Variables (`.env`)

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PIAWG_HOST` | *(required)* | Your public DDNS domain or static public IP (IPv4 or IPv6, without port) |
| `PIAWG_PORT` | `443` | UDP listen port inside the container (forward this UDP port on your router) |
| `PIAWG_ENDPOINT_PORT` | *(empty)* | Optional public UDP port written into client `Endpoint` / QR codes (defaults to `PIAWG_PORT`; useful for asymmetric port forwarding or Unraid Bridge port mapping) |
| `PIAWG_DNS1` | `1.1.1.1` | Primary DNS pushed to VPN clients (e.g. `1.1.1.1`, `8.8.8.8`, or your home Pi-hole / AdGuard Home IP) |
| `PIAWG_DNS2` | *(empty)* | Optional secondary DNS |
| `PIAWG_SUBNET` | `10.8.1` | VPN client subnet prefix (allocates `.2`–`.254`; also accepts `10.8.1.0/24`; initial setup only) |
| `PIAWG_MTU` | `1280` | Tunnel MTU (`1280` prevents hanging sites on 4G/5G, hotel Wi-Fi, IPv6, and AWG obfuscation; fiber users can optionally use `1350`–`1380`) |
| `PIAWG_ALLOWED_IPS` | `0.0.0.0/0` | Client routing (`0.0.0.0/0` = full tunnel) |
| `PIAWG_KEEPALIVE` | `25` | `PersistentKeepalive` interval in seconds (`0` to disable) |
| `PIAWG_USE_PSK` | `1` | Generate a PresharedKey (PSK) for new clients by default (`1` = yes, `0` = no) |
| `PIAWG_IPV6_BLOCK` | `1` | Automatic IPv6 leak protection (`1` = enabled, `0` = disabled) |
| `PIAWG_LAN_BYPASS` | *(empty)* | Optional comma-separated home LAN subnet(s) (e.g. `192.168.1.0/24`) to show real VPN IPs on your LAN. `Host` / `Custom` mode only (requires a static route on your router for `PIAWG_SUBNET`). Leave empty otherwise. |
| `PIAWG_EGRESS_DEV` | *(auto)* | Optional egress network interface for NAT (e.g. `eth0`, `ens18`, `wlan0`). Auto-detected when empty; mainly for multi-NIC `Host` mode. |
| `TZ` | `UTC` | Container timezone for logs, timestamps, and traffic graphs |

---

## Command Reference

Run commands with `docker exec -it piawg piawg <command> [options]`.

> **Tip:** Add `alias piawg='docker exec -it piawg piawg'` to `~/.bashrc` or `~/.zshrc` so you can simply type `piawg -a`, `piawg -stat`, or `piawg -d`.

| Command | Sub-Options | Description |
| :--- | :--- | :--- |
| `piawg -a` | `[name]`, `-n <name>`, `-psk`, `-no-psk`, `-ipv4`, `-y`, `-h` | Create a new client profile |
| `piawg -c` | `-b`, `-h` | List connected clients and live session transfer (`-b` for raw bytes) |
| `piawg -d` | `-h` | Run server, network, NAT, IPv6, and obfuscation diagnostics |
| `piawg -l` | `-h` | List all enabled and disabled clients |
| `piawg -qr` | `[client...]`, `-a256`, `-h` | Display client QR code (`-a256` for compact 256-color QR) |
| `piawg -s` | `[client...]`, `-h` | Print one or more client `.conf` files |
| `piawg -r` | `[client...]`, `-y`, `-h` | Permanently remove one or more clients and revoke access |
| `piawg -off` | `[client...]`, `-y`, `-v`, `-h` | Temporarily disable one or more clients (`-v` lists disabled clients) |
| `piawg -on` | `[client...]`, `-y`, `-v`, `-h` | Re-enable one or more disabled clients (`-v` lists disabled clients) |
| `piawg -bk` | `-h` | Back up server config, keys, client profiles, and traffic history to `./data/backups/` |
| `piawg -rs` | `[number\|file.tgz]`, `-y`, `-force`, `-h` | Restore a backup from `./data/backups/` |
| `piawg -sync` | `-dry-run`, `-h` | Sync `Endpoint`, `MTU`, and obfuscation settings to all client `.conf` files |
| `piawg -obfs` | `[2.0\|3.1\|rotate\|utr\|1.5]`, `-y`, `-h` | Switch obfuscation profile or rotate parameters |
| `piawg -stat` | `[client\|awg0]`, `-live`, `-h` | Show traffic summary, historical graphs, or live bandwidth monitor |
| `piawg -h` | — | Show the CLI help dialog |

### Practical Everyday Examples

```bash
# Add a new client interactively (prompts for name & QR code)
piawg -a

# Add a client non-interactively (with custom name, or IPv4-only for strict routers)
piawg -a -n macbook-pro -y
piawg -a -n travel-router -ipv4 -y
piawg -a -n guest-phone -no-psk -y

# Show a client QR code (use -a256 if your terminal prefers compact colors)
piawg -qr iphone-16-pro
piawg -qr -a256 iphone-16-pro

# See who is currently connected (or show exact raw byte counts)
piawg -c
piawg -c -b

# Pause a client temporarily, check disabled clients, then re-enable it
piawg -off ipad-air -y
piawg -off -v
piawg -on ipad-air -y

# Permanently remove a client without confirmation prompt
piawg -r old-phone -y

# Check server health and configuration
piawg -d
```

---

## Traffic Stats & Live Monitor (`piawg -stat`)

PiAWG automatically collects per-client bandwidth statistics in the background and stores your history in `./data/traffic.db` (included in backups and preserved across container updates). All stats are shown from the **client's perspective**: **Down** (green) is data downloaded by the client, and **Up** (cyan) is data uploaded by the client.

### 1. Rolling Traffic Summary (`piawg -stat`)

Run `piawg -stat` with no arguments for a clean overview of every client across **24 Hours**, **7 Days**, **30 Days**, **1 Year**, and **All-Time**, plus a combined **TOTAL** row:

```bash
piawg -stat
```

![PiAWG Traffic Summary](assets/stat-summary.png)

### 2. Historical Traffic Graphs (`piawg -stat awg0` / `piawg -stat <client>`)

Pass your server interface (`awg0`) for combined server-wide traffic, or pass any client name (e.g. `piawg -stat macbook-pro`) to view mirrored **Daily**, **Weekly**, **Monthly**, and **Yearly** graphs with peak, average, and total figures. The red line marks the boundary between the previous period and the current window.

```bash
piawg -stat awg0
piawg -stat macbook-pro
```

<img src="assets/stat-graphs.png" alt="PiAWG Traffic Graphs" width="680" />

### 3. Real-Time Bandwidth Monitor (`piawg -stat -live`)

Watch live per-client download/upload speeds alongside rolling 24-hour totals, refreshing every second (press `Ctrl+C` to exit):

```bash
piawg -stat -live
```

![PiAWG Live Bandwidth Monitor](assets/stat-live.gif)

---

## Obfuscation Profiles (`piawg -obfs`)

PiAWG disguises WireGuard packets so VPN connections keep working reliably on restrictive networks (hotels, public Wi-Fi, or ISP throttling).

| Profile | Best For | Notes |
| :--- | :--- | :--- |
| **`2.0`** *(default)* | Everyday use, official AmneziaWG apps, UniFi Travel Router (`6.6.123+`) | Balanced DPI obfuscation with broad app and travel-router compatibility |
| **`3.1`** | Restrictive networks & official AmneziaWG 3.1 apps | Stronger anti-DPI obfuscation (not compatible with UniFi Travel Router) |
| **`rotate`** | Refreshing obfuscation values | Keeps your current profile (`2.0` or `3.1`) and generates fresh parameters |
| **`utr`** / **`1.5`** *(legacy)* | Older UniFi Travel Router firmware (`< 6.6.123`) or older AWG 1.5 clients | CLI-only legacy fallbacks if an older device cannot import `2.0` |

### Switching Profiles or Rotating Parameters

```bash
# Open interactive menu (choose 2.0, 3.1, or rotate)
piawg -obfs

# Switch or rotate directly without prompts
piawg -obfs 3.1 -y
piawg -obfs rotate -y

# Legacy CLI-only fallbacks when needed for older routers/clients
piawg -obfs utr -y
piawg -obfs 1.5 -y
```

`piawg -obfs` automatically creates a backup first, updates the server and all client `.conf` files (including disabled clients), and reloads the tunnel without restarting the container.

> **Important:** After switching profiles or rotating parameters, re-import the updated `.conf` file from `./data/configs/<name>.conf` or rescan the QR code (`piawg -qr <name>`) on your devices.

### Built-in TCP MSS Clamping (Travel-Router Ready)

When connecting behind a travel router (like a **UniFi Travel Router**) on hotel Wi-Fi or cellular networks, standard VPN tunnels can sometimes connect fine yet stall when loading certain HTTPS websites. PiAWG combines a safe `MTU = 1280` default with automatic server-side TCP MSS clamping so websites and apps load smoothly without manual router tweaks.

<details>
<summary>Optional: UniFi Travel Router (UTR) TTL Tip</summary>

Most devices send packets with a default TTL of `64`. Passing through a travel router lowers it to `63`, which some paid hotel, flight, or cruise Wi-Fi portals use to block connection sharing. Setting **TTL Send = `65`** and **TTL Receive = `65`** on the UTR offsets that extra hop (`65 - 1 = 64`).

</details>

---

## IPv6 Leak Protection & `-ipv4` Mode

- **Protected by default (`PIAWG_IPV6_BLOCK=1`):** On dual-stack networks (such as 5G or modern home broadband), devices may send IPv6 traffic outside an IPv4-only VPN tunnel and expose your real IP. PiAWG blocks IPv6 inside the tunnel by default so apps fall back to IPv4 immediately with no timeouts.
- **Requirement:** Needs `net.ipv6.conf.all.forwarding=1` in your container `sysctls` (already included in `docker-compose.yml` and the Unraid template). If omitted, PiAWG logs a warning and leaves IPv6 leak protection off.
- **When to use `-ipv4`:** Some routers or older clients reject VPN configs that include an IPv6 address or `::/0`. Generate a pure IPv4 profile for those devices with:
  ```bash
  piawg -a -n travel-router -ipv4
  ```
- **Disabling leak protection:** Set `PIAWG_IPV6_BLOCK=0` in `.env` if you don't need it, though leaving it enabled has no downside.

---

## Sync, Backup & Restore

### Syncing Client Configs (`piawg -sync`)

If you change `PIAWG_HOST`, `PIAWG_PORT`, `PIAWG_ENDPOINT_PORT`, or `PIAWG_MTU` in `.env` and recreate the container, run `-sync` to propagate those updates to all existing client `.conf` files:

```bash
# Preview which client configs would change without modifying anything
piawg -sync -dry-run

# Apply updates to all client configs
piawg -sync
```

Then re-import or rescan (`piawg -qr <name>`) on any affected device.

### Backing Up (`piawg -bk`)

Create a timestamped `.tgz` backup containing your server config, keys, client profiles, and traffic database in `./data/backups/`:

```bash
piawg -bk
```

### Restoring (`piawg -rs`)

Restore from `./data/backups/` interactively or by filename/number:

```bash
# Interactive backup picker
piawg -rs

# Restore a specific backup non-interactively
piawg -rs 1 -y
piawg -rs piawg-backup-20261216-120000.tgz -y

# Restore onto a server using a different Docker network mode (e.g. Bridge -> Host or Unraid br0)
piawg -rs 1 -y -force
```

---

## Upgrading from v1.6 to v1.7

Upgrading the Docker image (`docker compose pull && docker compose up -d`) automatically keeps your existing keys, clients, and configs in `./data` intact—no need to re-import client profiles.

In **v1.7**, all CLI commands and sub-options are standardized to **single-dash** flags (legacy dashless words and double-dash flags were removed). Update any personal scripts or aliases using the mapping below:

| v1.6 (Removed) | v1.7 (Current) | Purpose |
| :--- | :--- | :--- |
| `piawg add` / `piawg --add` | `piawg -a` | Create a client profile |
| `piawg clients` / `piawg --clients` | `piawg -c` | List connected clients |
| `piawg debug` / `piawg --debug` | `piawg -d` | Run diagnostics |
| `piawg list` / `piawg --list` | `piawg -l` | List all clients |
| `piawg qrcode` / `piawg --qrcode` | `piawg -qr` | Show client QR code |
| `piawg show` / `piawg --show` | `piawg -s` | Print client `.conf` |
| `piawg remove` / `piawg --remove` | `piawg -r` | Remove client(s) |
| `piawg off` / `piawg --off` | `piawg -off` | Disable client(s) |
| `piawg on` / `piawg --on` | `piawg -on` | Re-enable client(s) |
| `piawg backup` / `piawg --backup` | `piawg -bk` | Create a backup |
| `piawg restore` / `piawg --restore` | `piawg -rs` | Restore a backup |
| `piawg sync` / `piawg --sync` | `piawg -sync` | Sync server settings to client configs |
| `piawg obfs` / `piawg --obfs` | `piawg -obfs` | Switch or rotate obfuscation profile |
| `piawg help` / `piawg --help` | `piawg -h` | Show help |
| *(new in v1.7)* | `piawg -stat` | Traffic summary, graphs & `-live` monitor |
| `--name <name>` | `-n <name>` | Client name for `-a` |
| `--psk` / `--no-psk` | `-psk` / `-no-psk` | Enable or skip PresharedKey for `-a` |
| `--ipv4` | `-ipv4` | Create an IPv4-only client profile in `-a` |
| `--yes` | `-y` | Skip confirmation prompts |
| `--ansi256` | `-a256` | Compact 256-color QR code for `-qr` |
| `piawg -c bytes` / `--bytes` | `piawg -c -b` | Raw byte counts in `-c` |
| `--dry-run` | `-dry-run` | Preview changes in `-sync` |
| `--force` | `-force` | Allow cross-network-mode restore in `-rs` |
| `--help` / `help` | `-h` | Show command usage |

---

## Troubleshooting

- **VPN connects (or handshake fails) with no internet:** Check that UDP `PIAWG_PORT` is forwarded on your router to the right LAN IP, confirm `PIAWG_HOST` resolves to your public IP, and run `docker exec -it piawg piawg -d`.
- **Port `443/udp` conflict in `Host` mode:** Another service (like Nginx or Caddy using HTTP/3) may already listen on UDP `443`. Change `PIAWG_PORT` in `.env` (e.g. `51820`), restart the container, update your router's port forward, and run `piawg -sync`.
- **Websites hang on 4G/5G or hotel Wi-Fi:** Make sure `PIAWG_MTU=1280` is set. If upgrading from an older setup using `1350`, update `PIAWG_MTU=1280`, recreate the container, run `piawg -sync`, and re-import your client config.
- **Clients stopped connecting after `piawg -obfs`:** Changing or rotating obfuscation updates the tunnel parameters. Re-import `./data/configs/<name>.conf` or rescan with `piawg -qr <name>`.

---

## Advanced & Optional

<details>
<summary>Optional: Host Performance Tuning (Raspberry Pi / Linux UDP Buffers &amp; BBR)</summary>

Standard Linux hosts (such as Raspberry Pi OS) default to small UDP socket buffers, which can limit speeds over high-latency mobile networks. You can optionally tune your **Linux host** (not inside the container) by creating `/etc/sysctl.d/99-piawg-bbr.conf`:

```ini
# Enable FQ pacing + BBR congestion control and larger UDP buffers
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 7500000
net.core.wmem_max = 7500000
```

Apply with:

```bash
sudo sysctl -p /etc/sysctl.d/99-piawg-bbr.conf
```

*(Modern Unraid releases already enable `fq`, `bbr`, and larger buffers by default, so no tuning is usually needed on Unraid.)*

</details>

<details>
<summary>Repository Structure</summary>

```text
.
├── .github/workflows/
│   └── docker-publish.yml   # Multi-arch (amd64 + arm64) auto-build & publish to GHCR
├── assets/
│   ├── piawg-icon.png       # Project icon
│   ├── stat-summary.png     # Traffic summary preview
│   ├── stat-graphs.png      # Historical traffic graphs preview
│   └── stat-live.gif        # Live bandwidth monitor preview
├── bin/
│   ├── piawg                # PiVPN-style management CLI
│   └── piawg-stat           # Traffic collector, graphs & live bandwidth monitor
├── completions/
│   └── piawg                # Bash completion inside the container
├── docker/
│   ├── entrypoint.sh        # Container startup, auto-init & config sync
│   └── .env.example         # Docker Compose environment template
├── tests/
│   └── test_piawg.sh        # Automated Docker & CLI test suite
├── Dockerfile               # Multi-stage build (amneziawg-go + amneziawg-tools + piawg)
├── docker-compose.yml       # Universal Docker Compose setup
└── README.md
```

</details>

<details>
<summary>Running Tests</summary>

```bash
./tests/test_piawg.sh
```

</details>

---

## License & Credits

This project is licensed under the [MIT License](LICENSE).

- **AmneziaWG**: Docker image bundles [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go) (MIT License, Copyright © WireGuard LLC / Amnezia VPN) and [amneziawg-tools](https://github.com/amnezia-vpn/amneziawg-tools) (GPLv2). Upstream license texts are included inside the image under `/usr/share/doc/piawg/`.
- **PiVPN**: CLI design and workflow inspired by the [PiVPN Project](https://github.com/pivpn/pivpn) (MIT License).
