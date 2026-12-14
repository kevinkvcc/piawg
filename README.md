<p align="center">
  <img src="assets/piawg-icon.png" alt="PiAWG Logo" width="128" height="128" />
</p>

<h1 align="center">PiAWG</h1>

<p align="center">
  <strong>Zero-config AmneziaWG VPN server in Docker with a PiVPN-style CLI.</strong>
</p>

<p align="center">
  DPI obfuscation (AWG 2.0 / 3.1) · QR codes · Travel-router ready · No kernel module required
</p>

<p align="center">
  <a href="https://github.com/kevinkvcc/piawg/releases/latest"><img src="https://img.shields.io/github/v/release/kevinkvcc/piawg" alt="Latest Release" height="20" /></a>
  <a href="https://github.com/kevinkvcc/piawg/actions/workflows/docker-publish.yml"><img src="https://img.shields.io/github/actions/workflow/status/kevinkvcc/piawg/docker-publish.yml?label=build" alt="Docker Build" height="20" /></a>
  <img src="https://img.shields.io/badge/arch-amd64%20%7C%20arm64-blue" alt="Architectures: amd64 | arm64" height="20" />
  <a href="https://github.com/kevinkvcc/piawg/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="License: MIT" height="20" /></a>
</p>

---

## Features

- **Zero-config startup**: Auto-generates keys, Pure AmneziaWG `2.0` obfuscation parameters (with RFC 5780 STUN `I1`), and server config on first boot—no manual editing required.
- **PiVPN-style CLI (`piawg`)**: Familiar commands to add clients (with first-time profile onboarding), display QR codes, switch/rotate obfuscation (`piawg -obfs`), disable/enable, backup/restore, and sync configs.
- **Multi-profile & UniFi Travel Router ready**: Defaults to Pure AWG `2.0` (compatible with official apps & UniFi Travel Router firmware `6.6.123+`), with one-command switching to AWG `3.1` (strongest anti-DPI), plus built-in TCP MSS Clamping to prevent hanging websites on hotel Wi-Fi and LTE.
- **Automatic IPv6 leak prevention**: Routes client IPv6 traffic (`::/0`) into the tunnel over a deterministic ULA `/64` and immediately rejects forwarded IPv6 via `ip6tables` (`icmp6-adm-prohibited`), preventing IPv6 leaks on dual-stack networks with instant IPv4 fallback and zero timeouts. Gracefully falls back to IPv4-only when unsupported, with a `-ipv4` CLI opt-out for strict routers.
- **All Docker network modes**: Works out of the box on `Bridge`, `Host`, and `Custom` (`ipvlan` / `macvlan`, e.g. Unraid `br0` / `br1`).
- **Minimal privileges**: Runs without `--privileged`—requires only the `NET_ADMIN` capability and `/dev/net/tun`.
- **Runs anywhere (`amd64` + `arm64`)**: Always uses its bundled userspace `amneziawg-go` (independent of host kernel modules) for consistent AWG `2.0`/`3.1` compatibility across Linux, Raspberry Pi, Unraid, and Synology DSM.

---

## Quick Start (Docker Compose)

1. Download [docker-compose.yml](docker-compose.yml) and [docker/.env.example](docker/.env.example) (or clone this repo):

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
      # Automatic IPv6 leak prevention (ULA + ip6tables FORWARD REJECT; 1=auto-probe & enable, 0=disable)
      - PIAWG_IPV6_BLOCK=${PIAWG_IPV6_BLOCK:-1}
      # Optional: comma-separated LAN CIDRs to bypass NAT (e.g. 192.168.1.0/24)
      - PIAWG_LAN_BYPASS=${PIAWG_LAN_BYPASS:-}
      # Optional: override auto-detected egress interface for NAT (mainly for multi-NIC host mode)
      - PIAWG_EGRESS_DEV=${PIAWG_EGRESS_DEV:-}
```

</details>

2. Edit `.env` and set **`PIAWG_HOST`** to your public DDNS domain or static IP (remember to forward `PIAWG_PORT` UDP on your router).

3. Start the container:

```bash
docker compose up -d
```

4. Verify diagnostics and create your first client:

```bash
docker exec -it piawg piawg -d
docker exec -it piawg piawg -a
```

5. Connect your device:
   - Install the official **AmneziaWG** client app (available for iOS, Android, Windows, and macOS).
   - Scan the QR code directly in your terminal (`docker exec -it piawg piawg -qr <name>`), or import the generated `.conf` file from `./data/configs/<name>.conf`.

> **Unraid:** Unraid users can install PiAWG directly from **Community Applications** by searching `PiAWG`.

> **First-Time Setup Prompt:** On a brand-new installation (0 clients), running `piawg -a` in an interactive terminal prompts once to choose a protocol profile (`2.0` default on Enter, or `3.1`). Non-interactive calls automatically keep the current profile (`2.0`), and the prompt is not repeated afterward.

> **Network Modes:**
> - **`Bridge`:** Default mode. Uses `docker-compose.yml` as-is; forward the UDP port on your router to the **host IP**.
> - **`Host`:** Shares the host network (`network_mode: host`). Remove `ports:` and `sysctls:`, set `PIAWG_PORT`, and forward it to the **host IP**.
> - **`Custom`:** Dedicated container LAN IP (`ipvlan` / `macvlan`, e.g. `br0`, `br1`). Remove `ports:`, set `PIAWG_PORT`, and forward it to the **container IP**.

---

## Updating

```bash
docker compose pull && docker compose up -d
```

Updating the image preserves your existing server and client configs in `./data`—there is no need to re-import `.conf` files or rescan QR codes, and connected clients will reconnect automatically once the container restarts.

---

## Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PIAWG_HOST` | *(required)* | Your public DDNS domain or static IP (IPv4 or IPv6) |
| `PIAWG_PORT` | `443` | UDP listen port inside the container (forward this UDP port on your router) |
| `PIAWG_ENDPOINT_PORT` | *(empty)* | Optional public UDP port written into client `Endpoint` / QR codes (defaults to `PIAWG_PORT`; useful for Unraid Bridge port remapping or asymmetric router forwarding) |
| `PIAWG_DNS1` | `1.1.1.1` | Primary DNS pushed to VPN clients |
| `PIAWG_DNS2` | *(empty)* | Optional secondary DNS |
| `PIAWG_SUBNET` | `10.8.1` | Client VPN subnet prefix (also accepts `10.8.1.0/24`; applies on initial setup only) |
| `PIAWG_MTU` | `1280` | Tunnel MTU (default `1280` prevents Path MTU blackholes on 4G/5G, hotel Wi-Fi, IPv6, and AWG 2.0/3.1 obfuscation; fiber users can optionally set `1350`–`1380`) |
| `PIAWG_ALLOWED_IPS` | `0.0.0.0/0` | Client routing (`0.0.0.0/0` = full tunnel) |
| `PIAWG_KEEPALIVE` | `25` | `PersistentKeepalive` interval in seconds (set `0` to disable) |
| `PIAWG_USE_PSK` | `1` | Generate a PresharedKey (`1` = enabled, `0` = disabled) |
| `PIAWG_IPV6_BLOCK` | `1` | Automatic IPv6 leak prevention via ULA + `ip6tables` `FORWARD REJECT` (`1` = auto-probe & enable, `0` = disable). Requires `--sysctl net.ipv6.conf.all.forwarding=1` and `PIAWG_MTU >= 1280`; gracefully falls back to IPv4-only with a warning if any check fails. |
| `PIAWG_LAN_BYPASS` | *(empty)* | Optional home LAN subnet(s) (e.g. `192.168.1.0/24`) to show real VPN IPs on your LAN.<br>`Host` / `Custom` mode only (requires a static route on your main router, e.g. route `10.8.1.0/24` via the container/host LAN IP); not supported in `Bridge` mode. |
| `PIAWG_EGRESS_DEV` | *(auto)* | Optional egress network interface for NAT masquerade (e.g. `eth0`, `ens18`, `wlan0`). Auto-detected from the default route when empty; usually only needed in `network_mode: host` on multi-NIC hosts. |
| `TZ` | `UTC` | Container timezone for logs and client creation timestamps |

All persistent configs, keys, client profiles, protocol initialization state (`.obfs_initialized`), and backups (`piawg -bk`) are stored in the mounted `./data` volume (`/etc/amnezia/amneziawg`) and preserved across backup/restore (`piawg -rs`).

---

## AmneziaWG Protocol Profiles & UniFi Travel Router Compatibility

**Which profile should I choose?**
- **Stay on default `2.0`:** Best for most users, official AmneziaWG apps, and UniFi Travel Router firmware `6.6.123+`.
- **Switch to `3.1` (`piawg -obfs 3.1`):** Strongest anti-DPI obfuscation; official AmneziaWG 3.1 apps only (not compatible with UTR).
- **Legacy CLI-only (`utr` / `1.5`):** Only needed for older UTR firmware (`< 6.6.123`), single-value `H1`–`H4` routers, or legacy AWG 1.5 clients.

PiAWG defaults to **Pure AmneziaWG `2.0`** on first boot—including 4 non-overlapping 32-bit `H1`–`H4` `min-max` ranges, collision-safe `S1`–`S4` padding, `Jmin`/`Jmax` within `10`–`120`, and an **RFC 5780 STUN Binding Request `I1`** packet—and supports switching or rotating profiles anytime via `piawg -obfs`:

| Profile | Target Clients | Key Obfuscation Behavior |
| :--- | :--- | :--- |
| **`2.0`** *(default)* | Official AmneziaWG apps & UniFi Travel Router (`6.6.123+`) | Non-overlapping 32-bit `H1`–`H4` `min-max` ranges, `S1`–`S4`, randomized `Jc`/`Jmin`/`Jmax`, STUN `I1` |
| **`3.1`** | Official AmneziaWG 3.1 apps only *(strongest anti-DPI; incompatible with UTR)* | `HeaderProtectionKey` + `RandomTrailers = on` + `ContentPaddingAddition = 10-100` + `DisableCookies = on` + randomized timers (`RekeyAfterTime`, `KeepaliveTimeout`), `H1`–`H4 = 1..4`, uniform `S1`–`S4 >= 12`, STUN `I1` |
| **`utr`** *(CLI-only)* | Older UTR firmware (`< 6.6.123`) or single-`H` routers | Legacy single-value `H1`–`H4` fallback (`piawg -obfs utr`) with AWG `2.0` `S1`–`S4`, randomized `Jc`/`Jmin`/`Jmax`, STUN `I1` |
| **`1.5`** *(CLI-only)* | Older AWG 1.5 clients | Strict legacy fallback (`piawg -obfs 1.5`) with `S1`–`S2`, single-value `H1`–`H4`, randomized `Jc`/`Jmin`/`Jmax`, STUN `I1` |

### Switching Profiles or Rotating Parameters (`piawg -obfs`)

```bash
# Interactive menu (2.0 / 3.1 / rotate)
docker exec -it piawg piawg -obfs

# Non-interactive switch or rotate (CLI-only legacy fallbacks 'utr' and '1.5' are also accepted)
docker exec -it piawg piawg -obfs 3.1 -y
docker exec -it piawg piawg -obfs utr -y
docker exec -it piawg piawg -obfs rotate -y
```

`piawg -obfs` automatically backs up your configs (`piawg -bk`), updates `awg0.conf`, strips stale fields and syncs all client `.conf` files (including `-off` disabled clients), safely rebuilds `awg0` without triggering container restarts, and verifies the live interface and `iptables` rules. Switching or rotating disconnects existing clients until they re-import their updated `.conf` or rescan their QR code (`piawg -qr <name>`).

> **Upgrading from an older PiAWG version?** Existing deployments keep their current `awg0.conf` untouched across image upgrades. Run `piawg -obfs` whenever you want to switch to Pure `2.0` / `3.1` or adopt the new RFC 5780 STUN `I1` packet.

### Built-in IPv6 Leak Prevention (`PIAWG_IPV6_BLOCK`)

On dual-stack client networks (such as 5G/LTE or home Wi-Fi with native IPv6), an IPv4-only VPN tunnel (`AllowedIPs = 0.0.0.0/0`) allows IPv6 traffic to bypass the VPN completely and leak your real IP/ISP.

When `PIAWG_IPV6_BLOCK=1` (default), PiAWG automatically probes the container environment at startup and, if supported:
- Derives a deterministic IPv6 ULA `/64` subnet from `PIAWG_SUBNET` (e.g., `10.8.1` → `fd00:10:8:1::/64`) and assigns `::1/64` to `awg0`.
- Adds a scoped `ip6tables` rule (`FORWARD -i awg0 -j REJECT --reject-with icmp6-adm-prohibited`) so forwarded IPv6 packets fail immediately instead of hanging for 5+ seconds, letting Happy Eyeballs fall back to IPv4 instantaneously.
- Generates dual-stack client configs by default (`Address = <v4>/32, <ula>::<id>/128`, `AllowedIPs = 0.0.0.0/0, ::/0`).

**Requirements & Graceful Fallback:** Docker containers need `--sysctl net.ipv6.conf.all.forwarding=1` (included in `docker-compose.yml`) and `PIAWG_MTU >= 1280`. If IPv6 is disabled, `net.ipv6.conf.all.forwarding` is not `1`, `ip6tables REJECT` is unavailable, or `PIAWG_MTU < 1280`, PiAWG logs a warning and gracefully falls back to IPv4-only mode without failing container startup.

**IPv4-Only Opt-Out (`-ipv4`):** For strict routers or clients that reject IPv6 fields on import, pass `-ipv4` (or `--ipv4`) when creating a peer:

```bash
docker exec -it piawg piawg -a my-router -ipv4
```

Both dual-stack and `-ipv4` peers coexist cleanly on the same server.

### Built-in TCP MSS Clamping (Fixes Hanging Websites on UTR)

When using a **UniFi Travel Router** over VPN (even with standard WireGuard, and especially with AmneziaWG's extra obfuscation overhead on hotel Wi-Fi or LTE), devices behind the router often experience Path MTU issues where the VPN connects and pings succeed, but certain HTTPS websites or apps hang or fail to load.

PiAWG automatically configures server-side **TCP MSS Clamping** (`iptables -I FORWARD 1 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu`) alongside the default `MTU = 1280`, dynamically adjusting TCP packet sizes to fit the tunnel without manual router tweaking.

> **Why `PIAWG_MTU=1280` by default?** `1280` is now the default to prevent Path MTU blackholes on 4G/5G cellular networks, hotel Wi-Fi, IPv6, and AWG 2.0/3.1 obfuscation (aligning with Tailscale, Cloudflare WARP, and official WireGuard mobile clients). Advanced users on pure fiber networks seeking maximum raw throughput can optionally override `PIAWG_MTU` to `1350`–`1380` (then run `docker exec -it piawg piawg -sync` and re-import client configs).

<details>
<summary>Optional: UniFi Travel Router (UTR) TTL Tip</summary>

Most devices send packets with a default TTL of `64`. Passing through a travel router reduces it to `63`, which some paid Wi-Fi hotspots (hotels, flights, cruises) use to detect and block connection sharing. Setting **TTL Send = `65`** and **TTL Receive = `65`** on the UTR offsets that extra hop (`65 - 1 = 64`), making traffic look like a single device.

</details>

---

## CLI Commands (`docker exec -it piawg piawg <cmd>`)

```text
piawg -a,  add       Create a client conf profile (first-time profile prompt, auto IP reuse, optional PSK, -ipv4 for IPv4-only)
piawg -c,  clients   List connected clients and transfer stats (-b for raw bytes)
piawg -d,  debug     Run server, interface, port, forwarding, NAT & active profile diagnostics
piawg -l,  list      List all clients and disabled clients
piawg -qr, qrcode    Show client QR code (-a256 supported, auto-redraw on terminal resize)
piawg -s,  show      Print the full conf profile of one or more clients
piawg -r,  remove    Remove one or more clients and revoke access (with confirmation)
piawg -off, off      Disable one or more clients without deleting keys (-v to list disabled)
piawg -on,  on       Re-enable one or more disabled clients (-v to list disabled)
piawg -bk, backup    Backup server config, keys & clients to ./data/backups/
piawg -rs, restore   Restore server config, keys & clients from ./data/backups/
piawg -sync, sync    Sync server Endpoint, MTU & obfuscation params to all client .conf files
piawg -obfs, obfs    Switch obfuscation profile (2.0 [default], 3.1; CLI-only legacy: utr, 1.5) or rotate
piawg -h,  help      Show help dialog
```

> **Tip:** Add `alias piawg='docker exec -it piawg piawg'` to your shell profile (`~/.bashrc` or `~/.zshrc`) to run shorter commands like `piawg -a` or `piawg -d`.

---

## Troubleshooting

- **VPN connects (or handshake fails) with no internet:** Verify UDP port forwarding for `PIAWG_PORT` on your router, double-check that `PIAWG_HOST` resolves to your public IP, and run `docker exec -it piawg piawg -d` to check interface, port, IP forwarding, and NAT status.
- **Port `443/udp` conflict in `Host` mode:** Another service (such as Nginx or Caddy with HTTP/3 QUIC) may already be using UDP `443`. Change `PIAWG_PORT` (e.g. `51820`), restart the container, and update your router's UDP port forward.
- **Some websites hang or video stalls on 4G/5G, hotel Wi-Fi, or IPv6:** PiAWG defaults to `PIAWG_MTU=1280` with built-in TCP MSS clamping to prevent Path MTU blackholes across cellular, hotel Wi-Fi, IPv6, and AWG 2.0/3.1 obfuscation (aligning with Tailscale, Cloudflare WARP, and official WireGuard mobile clients). If you upgraded from an older version still using `1350`, set `PIAWG_MTU=1280`, recreate the container, run `docker exec -it piawg piawg -sync`, and re-import the updated client config (or set MTU to `1280` directly in the app). Advanced users on pure fiber networks seeking maximum raw throughput can optionally override `PIAWG_MTU` to `1350`–`1380`.
- **Clients stopped connecting after `piawg -obfs`:** Switching or rotating obfuscation parameters invalidates previously exported client configs. Re-import the updated `.conf` from `./data/configs/<name>.conf` or rescan its QR code with `docker exec -it piawg piawg -qr <name>`.

---

## Advanced & Development

<details>
<summary>Optional: Host Performance Tuning (UDP Buffers &amp; BBR)</summary>

Because `amneziawg-go` runs in userspace, standard Linux hosts (such as Raspberry Pi OS, which defaults to ~208 KB UDP socket buffers and `cubic`) may see asymmetric download/upload speeds over high-latency external networks. You can optionally tune your **Linux host** (not inside the container) by creating `/etc/sysctl.d/99-piawg-bbr.conf`:

```ini
# Enable FQ pacing + BBR congestion control and larger UDP buffers for AmneziaWG
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 7500000
net.core.wmem_max = 7500000
```

Apply immediately with:

```bash
sudo sysctl --system
```

*(Note: Modern Unraid releases typically enable `fq`, `bbr`, and 4 MB buffers by default, so no host tuning is usually needed on Unraid.)*

</details>

<details>
<summary>Repository Structure</summary>

```text
.
├── .github/workflows/
│   └── docker-publish.yml   # Multi-arch (amd64 + arm64) auto-build & publish to GHCR
├── assets/
│   └── piawg-icon.png       # Project icon (256x256 RGBA PNG)
├── bin/
│   └── piawg                # PiVPN-style management CLI bundled in the image
├── completions/
│   └── piawg                # Bash completion inside the container
├── docker/
│   ├── entrypoint.sh        # Auto-init, .env sync, and iptables-legacy fallback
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
