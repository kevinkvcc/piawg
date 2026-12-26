<p align="center">
  <img src="assets/piawg-icon.png" alt="PiAWG Logo" width="128" height="128" />
</p>

<h1 align="center">PiAWG</h1>

<p align="center">
  <strong>Zero-config AmneziaWG VPN server in Docker with a PiVPN-style CLI.</strong>
</p>

<p align="center">
  DPI obfuscation (AWG 2.0 / 3.1) &amp; Native WireGuard · Zero Trust LAN isolation · Travel Router ready · Traffic stats &amp; live monitor · PiVPN migration · No kernel module required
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

- **AmneziaWG Obfuscation & Native WireGuard (`piawg -obfs`)**: Defaults to AmneziaWG `2.0` (official apps & UniFi Travel Router `6.6.123+`), with one-command switching to `3.1` (stronger anti-DPI) or standard WireGuard (`wg`, compatible with the official WireGuard app), plus quick parameter rotation anytime.
- **Zero Trust LAN Isolation (`piawg -lan`)**: Fresh installs isolate VPN clients from your home LAN and from each other by default (`WAN-only`), allowing only internet access, internal DNS (port `53`), and explicitly whitelisted IPs, subnets, or ports—enforced live on the server so changes take effect immediately with no disconnects or config re-imports.
- **Backup, Restore & Easy PiVPN Migration (`piawg -bk`, `piawg -rs`)**: Back up and restore your full setup, or import an existing PiVPN WireGuard `.tgz` backup directly—including disabled clients—with automatic safety checks before applying.
- **Built-in Traffic Stats & Live Monitor (`piawg -stat`)**: Track per-client and server-wide usage from 24 hours to all-time, view Daily / Weekly / Monthly / Yearly terminal graphs, and watch live 1-second bandwidth (press `Enter` to exit immediately).
- **Automatic IPv6 Leak Protection & Client Upgrade (`piawg -sync -ipv6`)**: Prevents IPv6 leaks on dual-stack networks by default with instant IPv4 fallback, upgrades older IPv4-only clients in place without recreating them, and supports `-ipv4` profiles for strict routers.
- **Easy Interactive Menu & Short Commands (`piawg`)**: No commands to memorize—just run `piawg` to manage everything from a simple numbered menu, or use short commands (`piawg -a`, `piawg -stat`) for quick tasks and scripts. Client lists are sorted by IP, pressing `Enter` cancels submenus and pickers safely (type `exit` at the root menu to quit), and changes ask before applying.
- **Home-Lab & Multi-Service Ready**: Works out of the box on Docker Compose, Raspberry Pi, Synology DSM, and Unraid (`Bridge`, `Host`, and `Custom` `br0` / `macvlan` / `ipvlan`). In `Host` mode, firewall rules are automatically limited to this container's VPN interface and subnet so it won't interfere with other VPNs or Docker services.
- **Zero-Config Startup**: Automatically creates keys, AmneziaWG `2.0` obfuscation settings, and server config on first start—no manual file editing required.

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
    security_opt:
      - no-new-privileges:true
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
      # Optional: leave empty for automatic detection (recommended); on multi-NIC/VLAN hosts, specify egress interface(s) (e.g. eth0 or br0,br1)
      - PIAWG_EGRESS_DEV=${PIAWG_EGRESS_DEV:-}
      # Optional: tunnel interface name (1-15 alphanumeric or '_' characters)
      - PIAWG_IFACE=${PIAWG_IFACE:-awg0}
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
  - **`Host`:** Set `network_mode: host`, remove `ports:` and `sysctls:`, and forward UDP `PIAWG_PORT` to the **host IP**. PiAWG automatically limits its firewall rules to its own VPN interface and subnet so it plays nicely with other Docker services, VPNs, and reverse proxies on the same host. To run multiple instances in `Host` mode side by side, give each container a unique `PIAWG_IFACE`, UDP port (`PIAWG_PORT`), VPN subnet (`PIAWG_SUBNET`), and config volume.
  - **`Custom` (`br0` / `macvlan` / `ipvlan`):** Give the container a dedicated LAN IP, remove `ports:`, and forward UDP `PIAWG_PORT` to the **container IP**. On hosts with strict reverse-path filtering (`rp_filter=1`), pass `--sysctl net.ipv4.conf.all.rp_filter=0 --sysctl net.ipv4.conf.default.rp_filter=0` (or add both under `sysctls:` in `docker-compose.yml`) instead of editing host OS sysctls.

### Updating

```bash
docker compose pull && docker compose up -d
```

Your server config, keys, client profiles, LAN rules, and traffic history live in `./data` (`/etc/amnezia/amneziawg`) and are preserved automatically across updates. Connected clients reconnect on their own.

> **Updating to v2.0:** Existing `v1.x` installations and restored `v1.x` / PiVPN backups keep LAN isolation paused at first (`default=allow`) so existing admin devices are never locked out. Grant your admin device full LAN access (`piawg -lan -full <your-device>`), then enable Zero Trust isolation (`piawg -lan -default deny`). If you have older IPv4-only clients and want IPv6 leak protection, run `piawg -sync -ipv6`.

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
| `PIAWG_EGRESS_DEV` | *(auto)* | Leave empty for automatic detection (recommended). Only set this on multi-NIC or VLAN hosts if you want to pick specific egress network interface(s) (e.g. `eth0` or `br0,br1`). |
| `PIAWG_IFACE` | `awg0` | Optional tunnel interface name (1–15 alphanumeric or `_` characters, e.g. `wg0`). Used dynamically across CLI commands, firewall rules, diagnostics, and `-stat`. |
| `TZ` | `UTC` | Container timezone for logs, timestamps, and traffic graphs |

---

## Command Reference

Run commands with `docker exec -it piawg piawg <command> [options]`.

> **Tip:** Add `alias piawg='docker exec -it piawg piawg'` to `~/.bashrc` or `~/.zshrc` so you can simply type `piawg -a`, `piawg -stat`, or `piawg -d`.

| Command | Sub-Options | Description |
| :--- | :--- | :--- |
| `piawg` | *(none, in a terminal)* | Open the interactive menu |
| `piawg -a` | `[name]`, `-n <name>`, `-full`, `-psk`, `-no-psk`, `-ipv4`, `-y`, `-h` | Create a new client profile (`-full` grants full LAN access) |
| `piawg -c` | `-b`, `-h` | List connected clients and live session transfer (`-b` for raw bytes) |
| `piawg -d` | `-h` | Run server, network, firewall, LAN isolation, IPv6, and obfuscation diagnostics |
| `piawg -l` | `-h` | List all enabled and disabled clients (sorted by IP address) |
| `piawg -qr` | `[client...]`, `-a256`, `-h` | Display client QR code (`-a256` for compact 256-color QR) |
| `piawg -s` | `[client...]`, `-h` | Print one or more client `.conf` files |
| `piawg -r` | `[client...]`, `-y`, `-h` | Permanently remove one or more clients and revoke access |
| `piawg -lan` | `[<client>]`, `-full <client>`, `-allow <-all\|<client>> <target...>`, `-deny <-all\|<client>> <target...>`, `-reset <client>`, `-default <deny\|allow> [-y]`, `-h` | Manage Zero Trust LAN isolation & global/per-client whitelists |
| `piawg -off` | `[client...]`, `-y`, `-v`, `-h` | Temporarily disable one or more clients (`-v` lists disabled clients) |
| `piawg -on` | `[client...]`, `-y`, `-v`, `-h` | Re-enable one or more disabled clients (`-v` lists disabled clients) |
| `piawg -bk` | `-h` | Back up server config, keys, client profiles, LAN rules, and traffic history to `./data/backups/` |
| `piawg -rs` | `[number\|file.tgz]`, `-y`, `-force`, `-h` | Restore a PiAWG backup or import a PiVPN WireGuard backup from `./data/backups/` |
| `piawg -sync` | `[-ipv6 [-all\|<client>] [-y]]`, `-dry-run`, `-h` | Sync `Endpoint`, `MTU`, and obfuscation settings to all client `.conf` files, or add IPv6 leak protection to older clients (`-ipv6`) |
| `piawg -obfs` | `[2.0\|3.1\|rotate\|wg\|utr\|1.5]`, `-y`, `-h` | Switch protocol/obfuscation profile or rotate parameters |
| `piawg -stat` | `[client\|<iface>]`, `-live`, `-h` | Show traffic summary, historical graphs (`awg0` or custom `PIAWG_IFACE`), or live bandwidth monitor |
| `piawg -h` | — | Show the CLI help dialog |

### Interactive Menu & Safety Defaults

Running `piawg` with no arguments in a terminal opens a simple numbered menu (item `11` shows your active interface, `awg0` by default):

<img src="assets/interactive-menu.png" alt="PiAWG Interactive Menu" width="560" />

- **Safe Defaults Everywhere:** Pressing empty `Enter` safely cancels submenus and pickers (type `exit` at the root menu to quit), and state-changing confirmations default to No (`[y/N]`) unless you pass `-y`.
- **Sorted by IP:** All client lists and pickers sort clients in ascending IP order (e.g. `.2`, `.3`, …, `.10`).
- **Immediate Sync During Batch Changes:** Disabling, enabling, or removing multiple clients applies each confirmed change right away, so cancelling partway or losing SSH never leaves a disabled client still connected.

### Practical Everyday Examples

```bash
# Open the interactive menu
piawg

# Add a new client interactively (prompts for name, LAN access & QR code)
piawg -a

# Add a client non-interactively (WAN-only by default, or -full for full LAN access)
piawg -a -n macbook-pro -full -y
piawg -a -n travel-router -ipv4 -y
piawg -a -n guest-phone -no-psk -y

# Grant a friend access to only one Jellyfin server port, while keeping the rest of your LAN isolated
piawg -lan -allow guest-phone 192.168.1.50:8096/tcp
piawg -lan guest-phone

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

## Zero Trust LAN Isolation (`piawg -lan`)

Fresh installs default to `WAN-only`, so VPN clients can browse the internet and use any configured internal DNS (such as Pi-hole or AdGuard Home) while staying isolated from your home LAN devices and from each other. When you want to grant a trusted device full LAN access or open a single service port, changes take effect immediately on the server with no disconnects and no `.conf` re-imports.

```bash
# View LAN policy overview (opens interactive LAN menu in a terminal)
piawg -lan

# View detailed LAN access & internal DNS rules for one client
piawg -lan friend2

# Grant an admin device full LAN access (clears any previous specific rules)
piawg -lan -full my-phone

# Whitelist specific LAN IPs, subnets, or single ports (omit /tcp or /udp to allow both)
piawg -lan -allow friend1 192.168.1.50:8096/tcp
piawg -lan -allow friend2 192.168.2.0/24 192.168.1.50:443

# Allow or remove a global LAN target for all clients (current and future)
piawg -lan -allow -all 192.168.1.12:443/tcp
piawg -lan -deny -all 192.168.1.12:443/tcp

# Remove a whitelisted target, or reset a client back to WAN-only
piawg -lan -deny friend2 192.168.1.50:443
piawg -lan -reset friend1

# Temporarily pause LAN isolation globally (preserves all saved rules) or re-enable Zero Trust
piawg -lan -default allow
piawg -lan -default deny
```

**Interactive LAN Menu (`piawg -lan` in a terminal):**

<img src="assets/lan-menu.png" alt="PiAWG Interactive LAN Access Menu" width="560" />

**Client LAN Overview (`piawg -lan` non-interactive or menu option `1`):**

<img src="assets/lan-overview.png" alt="PiAWG Client LAN Access Overview" width="660" />

<details>
<summary>How it works: LAN isolation &amp; live reloads</summary>

- **Policy file (`./data/lan-access.conf`):** Fresh installs start with `default=deny`, automatically allowing TCP/UDP port `53` to any configured internal DNS server while blocking private LAN subnets, Docker networks, host services, and peer-to-peer VPN traffic.
- **Server-side enforcement:** Blocked connections are rejected immediately via `iptables` (`tcp-reset` for TCP, `icmp-admin-prohibited` for non-TCP), so clients cannot bypass isolation by editing `AllowedIPs`.
- **Zero-gap updates:** All rule changes are applied atomically via `iptables-restore --noflush`, keeping active tunnels connected with no `.conf` re-imports.

</details>

---

## Traffic Stats & Live Monitor (`piawg -stat`)

PiAWG automatically collects per-client bandwidth statistics in the background and stores your history in `./data/traffic.db` (included in backups and preserved across container updates). All stats are shown from the **client's perspective**: **Down** (green) is data downloaded by the client, and **Up** (cyan) is data uploaded by the client.

### 1. Rolling Traffic Summary (`piawg -stat`)

Run `piawg -stat` with no arguments for a clean overview of every client across **24 Hours**, **7 Days**, **30 Days**, **1 Year**, and **All-Time**, plus a combined **TOTAL** row:

```bash
piawg -stat
```

![PiAWG Traffic Summary](assets/stat-summary.png)

### 2. Historical Traffic Graphs (`piawg -stat <iface>` / `piawg -stat <client>`)

Pass your active server interface (`awg0` by default, `wg0`, or your custom `PIAWG_IFACE`) for combined server-wide traffic, or pass any client name (e.g. `piawg -stat macbook-pro`) to view mirrored **Daily**, **Weekly**, **Monthly**, and **Yearly** graphs with peak, average, and total figures. The red line marks the boundary between the previous period and the current window.

```bash
piawg -stat awg0
piawg -stat macbook-pro
```

<img src="assets/stat-graphs.png" alt="PiAWG Traffic Graphs" width="680" />

### 3. Real-Time Bandwidth Monitor (`piawg -stat -live`)

Watch live per-client download/upload speeds alongside rolling 24-hour totals, refreshing every second (press `Enter` to exit immediately, or `Ctrl+C`):

```bash
piawg -stat -live
```

![PiAWG Live Bandwidth Monitor](assets/stat-live.gif)

---

## Protocol & Obfuscation Profiles (`piawg -obfs`)

PiAWG disguises WireGuard packets so VPN connections keep working reliably on restrictive networks (hotels, public Wi-Fi, or ISP throttling), and can also switch anytime to standard WireGuard mode—with no host kernel module required.

| Profile | Best For | Notes |
| :--- | :--- | :--- |
| **`2.0`** *(default)* | Everyday use, official AmneziaWG apps, UniFi Travel Router (`6.6.123+`) | Balanced DPI obfuscation with broad app and travel-router compatibility |
| **`3.1`** | Restrictive networks & official AmneziaWG 3.1 apps | Stronger anti-DPI obfuscation (not compatible with UniFi Travel Router) |
| **`rotate`** | Refreshing obfuscation values | Keeps your current obfuscated profile (`2.0` / `3.1` / `utr` / `1.5`) and generates fresh parameters (not applicable in `wg` mode) |
| **`wg`** *(CLI-only)* | Official WireGuard apps, PiVPN migrations, or non-obfuscated setups | Standard WireGuard mode (removes obfuscation settings cleanly so official WireGuard clients work out of the box) |
| **`utr`** / **`1.5`** *(CLI-only, legacy)* | Older UniFi Travel Router firmware (`< 6.6.123`) or older AWG 1.5 clients | Legacy fallbacks if an older device cannot import `2.0` |

### Switching Profiles or Rotating Parameters

```bash
# Open interactive menu (choose 2.0, 3.1, or rotate)
piawg -obfs

# Switch AmneziaWG profile or rotate parameters directly
piawg -obfs 2.0 -y
piawg -obfs 3.1 -y
piawg -obfs rotate -y

# Switch to standard WireGuard mode (CLI-only)
piawg -obfs wg -y

# Legacy fallbacks for older routers/clients (CLI-only)
piawg -obfs utr -y
piawg -obfs 1.5 -y
```

`piawg -obfs` automatically creates a backup first, updates the server and all client `.conf` files (including disabled clients), and reloads the tunnel without restarting the container.

> **Important:** After switching profiles or rotating parameters, re-import the updated `.conf` file from `./data/configs/<name>.conf` or rescan the QR code (`piawg -qr <name>`) on your devices.

### Built-in TCP MSS Clamping & Host-Mode Safety

When connecting behind a travel router (like a **UniFi Travel Router**) on hotel Wi-Fi or cellular networks, standard VPN tunnels can sometimes connect fine yet stall when loading certain HTTPS websites. PiAWG combines a safe `MTU = 1280` default with automatic server-side TCP MSS clamping so websites and apps load smoothly without manual router tweaks.

All firewall rules are automatically limited to this container's VPN interface and subnet, so PiAWG plays nicely with other services on the same host (Docker bridges, other VPNs, reverse proxies). Existing older setups are upgraded automatically on container restart and checked by `piawg -d`.

<details>
<summary>How it works: Firewall safety &amp; WireGuard mode</summary>

- **Isolated & lock-safe firewall rules:** Traffic forwarding, NAT, LAN bypass, LAN isolation, and packet-size (MSS) rules are strictly limited to PiAWG's own VPN interface and subnet, and use `iptables -w 5` / `ip6tables -w 5` lock-wait to avoid xtables lock contention with Docker or other host firewalls.
- **Multi-instance host mode:** Multiple PiAWG containers can share `network_mode: host` on the same machine as long as each uses a distinct `PIAWG_IFACE`, UDP port (`PIAWG_PORT`), VPN subnet (`PIAWG_SUBNET`), and config volume.
- **Automatic rule upgrades:** Older setups are upgraded automatically on container restart, and `piawg -d` verifies that everything is in place.
- **Built-in WireGuard mode:** Switching to `-obfs wg` simply strips obfuscation settings from your server and client configs (and restores them if you switch back to `2.0` or `3.1`) while using the same built-in VPN engine—no host kernel module needed.

</details>

<details>
<summary>Optional: UniFi Travel Router (UTR) TTL Tip</summary>

Most devices send packets with a default TTL of `64`. Passing through a travel router lowers it to `63`, which some paid hotel, flight, or cruise Wi-Fi portals use to block connection sharing. Setting **TTL Send = `65`** and **TTL Receive = `65`** on the UTR offsets that extra hop (`65 - 1 = 64`).

</details>

---

## IPv6 Leak Protection & `-ipv4` Mode

- **Protected by default (`PIAWG_IPV6_BLOCK=1`):** On dual-stack networks (such as 5G or modern home broadband), devices may send IPv6 traffic outside an IPv4-only VPN tunnel and expose your real IP. PiAWG blocks IPv6 inside the tunnel by default so apps fall back to IPv4 immediately with no timeouts.
- **Requirement:** Needs `net.ipv6.conf.all.forwarding=1` in your container `sysctls` (already included in `docker-compose.yml` and the Unraid template; for `network_mode: host`, set it on the host OS). If omitted, PiAWG logs a warning and leaves IPv6 leak protection off.
- **Upgrading older IPv4-only clients (`piawg -sync -ipv6`):** If you have existing IPv4-only clients (such as clients imported from PiVPN or created before IPv6 leak protection was enabled), you can add IPv6 leak protection to them in place without recreating them—if anything fails, existing configs remain untouched:
  ```bash
  # Interactive picker for eligible IPv4-only full-tunnel clients
  piawg -sync -ipv6

  # Preview or apply to all eligible clients (or a single client)
  piawg -sync -ipv6 -all -dry-run
  piawg -sync -ipv6 -all -y
  piawg -sync -ipv6 macbook-pro -y
  ```
  Then re-import `./data/configs/<name>.conf` or rescan `piawg -qr <name>` on updated devices.
- **When to use `-ipv4`:** Some routers or older clients reject VPN configs that include IPv6 addresses. Generate a pure IPv4 profile for those devices with:
  ```bash
  piawg -a -n travel-router -ipv4
  ```
- **Disabling leak protection:** Set `PIAWG_IPV6_BLOCK=0` in `.env` if you don't need it, though leaving it enabled has no downside.

<details>
<summary>How it works: IPv6 leak protection &amp; client upgrades</summary>

PiAWG assigns private local IPv6 addresses to clients and blocks outgoing IPv6 traffic at the server so devices don't silently leak IPv6 outside the tunnel—apps see the block right away and fall back to IPv4 without hanging. When running `piawg -sync -ipv6`, any partial changes are undone automatically if updating a file fails.

</details>

---

## Sync, Backup, Restore & PiVPN Migration

### Syncing Client Configs (`piawg -sync`)

If you change `PIAWG_HOST`, `PIAWG_PORT`, `PIAWG_ENDPOINT_PORT`, or `PIAWG_MTU` in `.env` and recreate the container, run `-sync` to propagate those updates to all existing client `.conf` files:

```bash
# Preview which client configs would change without modifying anything
piawg -sync -dry-run

# Apply updates to all client configs
piawg -sync

# Add IPv6 leak protection to existing IPv4-only full-tunnel clients
piawg -sync -ipv6 -all -dry-run
piawg -sync -ipv6 -all -y
```

Then re-import or rescan (`piawg -qr <name>`) on any affected device.

### Backing Up (`piawg -bk`)

Create a timestamped `.tgz` backup containing your server config, keys, client profiles, LAN rules, and traffic database in `./data/backups/`:

```bash
piawg -bk
```

### Restoring & Importing PiVPN Backups (`piawg -rs`)

Restore a native PiAWG backup—or migrate directly from a **PiVPN WireGuard** backup `.tgz`—by placing the archive in `./data/backups/` and running `piawg -rs`:

```bash
# Interactive backup picker
piawg -rs

# Restore or import a specific archive non-interactively
piawg -rs 1 -y
piawg -rs piawg-backup-20261216-120000.tgz -y

# Restore onto a server using a different Docker network mode (e.g. Bridge -> Host or Unraid br0)
piawg -rs 1 -y -force
```

**Migrating from PiVPN (WireGuard):**
- Imports standard PiVPN WireGuard `.tgz` backups directly—including disabled clients—with automatic safety checks before applying.
- Imported setups start in standard WireGuard (`wg`) mode so your existing WireGuard devices keep connecting right away; you can switch to AmneziaWG obfuscation anytime with `piawg -obfs 2.0` or `piawg -obfs 3.1`.
- PiVPN OpenVPN backups are not supported and will be rejected safely without changing your server.

<details>
<summary>How it works: PiVPN backup compatibility &amp; safety checks</summary>

Handles older PiVPN disabled-client formats and separate server key files, cleans up incompatible client names automatically, and checks custom firewall commands in the backup for safety before restoring.

</details>

---

## Troubleshooting

- **VPN connects and internet works, but I can't reach my home NAS, router, or LAN devices:** Fresh `v2.0` installs isolate VPN clients from your LAN by default (`WAN-only`). Grant your trusted device full LAN access with `piawg -lan -full <device>`, or open a specific service with `piawg -lan -allow <device> <ip:port/proto>`.
- **VPN connects (or handshake fails) with no internet:** Check that UDP `PIAWG_PORT` is forwarded on your router to the right LAN IP, confirm `PIAWG_HOST` resolves to your public IP, and run `docker exec -it piawg piawg -d`. On `Custom` (`br0` / `macvlan` / `ipvlan`) networks where `piawg -d` flags `rp_filter=1`, pass `--sysctl net.ipv4.conf.all.rp_filter=0 --sysctl net.ipv4.conf.default.rp_filter=0` to the container.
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
│   ├── interactive-menu.png # Interactive menu preview
│   ├── lan-menu.png         # Interactive LAN access menu preview
│   ├── lan-overview.png     # Client LAN access overview preview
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
