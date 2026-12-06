<p align="center">
  <img src="assets/piawg-icon.png" alt="PiAWG Logo" width="128" height="128" />
</p>

<h1 align="center">PiAWG Docker (<code>piawg</code>)</h1>

<p align="center">
  Universal multi-arch (<code>linux/amd64</code> + <code>linux/arm64</code>) Docker image for <strong>AmneziaWG</strong> (<code>amneziawg-go</code> + <code>amneziawg-tools</code>) with a PiVPN-style management CLI (<code>piawg</code>), automatic key &amp; obfuscation generation, QR code support, and <strong>UniFi Travel Router</strong> compatibility.
</p>

---

## Features

- **Zero manual server config**: On first boot, automatically generates server keys, random single-integer `H1`–`H4` obfuscation parameters (compatible with UniFi Travel Router and all AmneziaWG clients), `awg0.conf`, and `setupVars.conf`.
- **PiVPN-style CLI (`piawg`)**: Add, list, show, QR-encode, disable/enable, remove, backup/restore, and sync Endpoint, MTU, and obfuscation across clients with familiar commands.
- **Broad host compatibility**: Works on Linux, Raspberry Pi, Unraid, Synology DSM, and other NAS/container hosts (automatically falls back to `iptables-legacy` if the host kernel lacks `nf_tables`).
- **Live `.env` sync**: Updating `PIAWG_HOST`, `PIAWG_PORT`, `PIAWG_ENDPOINT_PORT`, `PIAWG_DNS1/2`, `PIAWG_MTU`, or `PIAWG_LAN_BYPASS` and restarting the container updates your config while preserving server keys, `H1`–`H4`, and existing clients—and alerts you on startup if existing client configs are out of sync (`piawg -sync`).

---

## Quick Start (Docker Compose)

1. Download [docker-compose.yml](docker-compose.yml) and [docker/.env.example](docker/.env.example) (or clone this repo):

```bash
cp docker/.env.example .env
```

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

> **Note (`network_mode: host` / `br0`):** `docker-compose.yml` defaults to Bridge mode (using `ports:` and `sysctls: net.ipv4.ip_forward=1`). In `Host` or `br0` (`macvlan`/`ipvlan`) network modes, Docker `ports:` mapping does not apply—change `PIAWG_PORT` directly instead. If you switch to `network_mode: host` (e.g., on a dedicated Raspberry Pi or Linux host), remove or comment out both `ports:` and `sysctls:`—Docker does not allow `--sysctl net.*` in the host network namespace, and the container will inherit `net.ipv4.ip_forward=1` directly from the host.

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
| `PIAWG_MTU` | `1350` | Tunnel MTU (recommended for AmneziaWG obfuscation overhead) |
| `PIAWG_ALLOWED_IPS` | `0.0.0.0/0` | Client routing (`0.0.0.0/0` = full tunnel) |
| `PIAWG_KEEPALIVE` | `25` | `PersistentKeepalive` interval in seconds (set `0` to disable) |
| `PIAWG_USE_PSK` | `1` | Generate a PresharedKey (`1` = enabled, `0` = disabled) |
| `PIAWG_LAN_BYPASS` | *(empty)* | Optional comma-separated LAN CIDRs to skip NAT masquerade (preserves real VPN client IPs for AdGuard/Pi-hole logs). **Recommended for `Host` or `Custom (br0/macvlan)` network mode with a router static route (`<PIAWG_SUBNET>.0/24` → host/container IP); leave empty in `Bridge` mode.** |
| `PIAWG_EGRESS_DEV` | *(auto)* | Optional egress network interface for NAT masquerade (e.g. `eth0`, `ens18`, `wlan0`). Auto-detected from the default route when empty; usually only needed in `network_mode: host` on multi-NIC hosts. |
| `TZ` | `UTC` | Container timezone for logs and client creation timestamps |

All persistent configs, keys, client profiles, and backups (`piawg -bk`) are stored in the mounted `./data` volume (`/etc/amnezia/amneziawg`).

---

## AmneziaWG Version & UniFi Travel Router Compatibility

Because **UniFi Travel Router** does not fully support all AmneziaWG 2.0 extensions (in particular, it rejects AWG 2.0 `min-max` range syntax in `H1`–`H4`), PiAWG's auto-generated server configuration intentionally uses an **AWG 1.5 / 2.0 hybrid profile** out of the box:

| Parameter | Protocol Level | Default Behavior in PiAWG |
| :--- | :--- | :--- |
| `Jc`, `Jmin`, `Jmax`, `S1`, `S2` | AWG 1.0+ | Randomized safe values on first boot |
| `H1`–`H4` | AWG 1.0 / 1.5 | **Single fixed 32-bit integers** (no `min-max` ranges) for UniFi Travel Router compatibility |
| `I1` | AWG 1.5 | QUIC-like Custom Protocol Signature (CPS) packet |
| `S3`, `S4` | AWG 2.0 | Standard padding (`S3 = 16`, `S4 = 24`) |

### Customizing for Strict AWG 1.5 or Full AWG 2.0

- **UniFi Travel Router compatibility (default)**: Keep `H1`–`H4` as single fixed integers—**do not** use `min-max` ranges (`piawg -d` will warn if range syntax is detected).
- **Strict AWG 1.5** (if a router or older client rejects `S3` / `S4`): Edit `./data/awg0.conf` and remove the `S3` and `S4` lines.
- **Full AWG 2.0** (if you do **not** need UniFi Travel Router compatibility and all clients support AWG 2.0): Edit `./data/awg0.conf` and replace `H1`–`H4` with four **non-overlapping** 32-bit `min-max` ranges (`> 4` and `<= 4294967295`):
  ```ini
  H1 = 100000000-199999999
  H2 = 200000000-299999999
  H3 = 300000000-399999999
  H4 = 400000000-499999999
  ```

After editing `./data/awg0.conf`, restart the container and sync all existing client configs:

```bash
docker compose restart
docker exec -it piawg piawg -sync
```

### Built-in TCP MSS Clamping (Fixes Hanging Websites on UTR)

When using a **UniFi Travel Router** over VPN (even with standard WireGuard, and especially with AmneziaWG's extra obfuscation overhead on hotel Wi-Fi or LTE), devices behind the router often experience Path MTU issues where the VPN connects and pings succeed, but certain HTTPS websites or apps hang or fail to load.

PiAWG automatically configures server-side **TCP MSS Clamping** (`iptables -I FORWARD 1 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu`) alongside the default `MTU = 1350`, dynamically adjusting TCP packet sizes to fit the tunnel without manual router tweaking.

### Optional: UniFi Travel Router (UTR) TTL Tip

Most devices send packets with a default TTL of `64`. Passing through a travel router reduces it to `63`, which some paid Wi-Fi hotspots (hotels, flights, cruises) use to detect and block connection sharing. Setting **TTL Send = `65`** and **TTL Receive = `65`** on the UTR offsets that extra hop (`65 - 1 = 64`), making traffic look like a single device.

---

## CLI Commands (`docker exec -it piawg piawg <cmd>`)

```text
piawg -a,  add       Create a client conf profile (auto IP reuse, synced MTU/obfs, optional PSK)
piawg -c,  clients   List connected clients and transfer stats (-b for raw bytes)
piawg -d,  debug     Run server, interface, port, forwarding, NAT & config diagnostics
piawg -l,  list      List all clients and disabled clients
piawg -qr, qrcode    Show client QR code (-a256 supported, auto-redraw on terminal resize)
piawg -s,  show      Print the full conf profile of one or more clients
piawg -r,  remove    Remove one or more clients and revoke access (with confirmation)
piawg -off, off      Disable one or more clients without deleting keys (-v to list disabled)
piawg -on,  on       Re-enable one or more disabled clients (-v to list disabled)
piawg -bk, backup    Backup server config, keys & clients to ./data/backups/
piawg -rs, restore   Restore server config, keys & clients from ./data/backups/
piawg -sync, sync    Sync server Endpoint, MTU & obfuscation params to all client .conf files
piawg -h,  help      Show help dialog
```

### Optional: Host Shell Shortcut

If you prefer running `piawg -c`, `piawg -a`, or `piawg -qr` directly on your host without typing `docker exec -it piawg` every time, add this helper function to your host `~/.bashrc` or `~/.zshrc` (works in both interactive terminals and pipes such as `piawg -s phone > phone.conf`):

```bash
piawg() { [ -t 0 ] && [ -t 1 ] && docker exec -it piawg piawg "$@" || docker exec piawg piawg "$@"; }
```

### Optional: Host Performance Tuning (UDP Buffers & BBR)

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

---

## Repository Structure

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

## Running Tests

```bash
./tests/test_piawg.sh
```

## License & Credits

This project is licensed under the [MIT License](LICENSE).

- **AmneziaWG**: Docker image bundles [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go) (MIT License, Copyright © WireGuard LLC / Amnezia VPN) and [amneziawg-tools](https://github.com/amnezia-vpn/amneziawg-tools) (GPLv2). Upstream license texts are included inside the image under `/usr/share/doc/piawg/`.
- **PiVPN**: CLI design and workflow inspired by the [PiVPN Project](https://github.com/pivpn/pivpn) (MIT License).
