# warp-setup

[**English**](README.md) · [Русский](README.ru.md)

[![ci](https://github.com/adiska143/warp-setup/actions/workflows/ci.yml/badge.svg)](https://github.com/adiska143/warp-setup/actions/workflows/ci.yml)

Cloudflare WARP as a **real system-wide tunnel** on systemd Linux, built on
[usque](https://github.com/Diniboy1123/usque) — an open MASQUE implementation of
the WARP protocol — with a DPI-resistant SNI override, automatic routing/DNS,
a fail-open watchdog, and an optional toggle in the Omarchy network panel.

```
app → warp0 (TUN) → usque → TLS 1.3 to 162.159.198.2:443 (SNI: www.cloudflare.com)
    → Cloudflare edge → WARP network → site
```

## Why

On some ISPs the official WARP client cannot even register: the provider drops
TLS handshakes whose SNI ends in `cloudflareclient.com`. `usque` lets you send a
different, allowed SNI, and Cloudflare still serves the MASQUE session. This
script packages that into a normal tunnel: routing, DNS and a watchdog, so every
app — including ones installed later — goes through WARP without per-app setup.

## How it works

1. **DPI bypass** — the TLS ClientHello carries `www.cloudflare.com` instead of
   `*.cloudflareclient.com`; the handshake passes the filter.
2. **Tunnel** — inside that TLS connection `usque` speaks MASQUE / CONNECT-IP
   (the same protocol the official client uses) and gets an address in the WARP
   network.
3. **Routing** — a `warp0` TUN device, `default dev warp0 metric 50`, and DNS
   `1.1.1.1` scoped to that interface. All of it is applied **only after a
   successful handshake** (`--on-connect`), so a failed tunnel never touches the
   network.
4. **Safety** — the endpoint is pinned to the physical gateway with a `/32`
   route (so the tunnel cannot loop into itself); a watchdog checks `warp=on`
   every 30 s and rolls back to a direct connection on failure (fail-open). Every
   step is bounded by `timeout`, so a bad tunnel costs seconds, not minutes.

## Requirements

- systemd and **systemd-resolved** (`resolvectl`)
- TUN support and `iproute2`
- root
- network access to GitHub (during install) and Cloudflare (for the tunnel)
- tested on **Omarchy / Arch Linux**; should work on other Arch-like and
  systemd-based distributions (see *Compatibility*)

## Install

From the latest release (no git needed):

```bash
curl -fsSL https://github.com/adiska143/warp-setup/releases/latest/download/warp-setup.sh -o warp-setup.sh
sudo bash warp-setup.sh
```

From source:

```bash
git clone https://github.com/adiska143/warp-setup
cd warp-setup
sudo ./warp-setup.sh            # install / update (idempotent)
./warp-setup.sh --check         # dependency check, no root needed
```

The script downloads `usque` (and `byedpi`, used only to get through the DPI
filter during registration), verifies their SHA-256, registers an account,
installs the units, and picks a working SNI automatically.

## Manage

```bash
systemctl status warp-tunnel.service
sudo systemctl stop  warp-tunnel.service     # back to direct internet
sudo systemctl start warp-tunnel.service     # tunnel on
journalctl -u warp-tunnel -f

curl -s https://www.cloudflare.com/cdn-cgi/trace | grep warp=   # warp=on
```

If you are on Omarchy, a **WARP** switch appears in the network panel (next to
the DNS row). Its polkit rule allows the user to start/stop only this one unit.

![WARP toggle in the Omarchy network panel](docs/panel.png)

## Uninstall

```bash
sudo ./warp-setup.sh --uninstall
```

Removes units, scripts, config, the polkit rule and the cloned Omarchy panel,
and restores the direct route.

## The DPI bypass and its limits

The bypass relies on the provider filtering by SNI and on Cloudflare accepting a
foreign SNI. That is a side effect, not a documented feature, so it can break.
The installer tries several SNI values (`www.cloudflare.com`, `cloudflare.com`,
`one.one.one.one`) and stores the working one in `/etc/warp-tunnel/sni`. If none
works on a given network, the tunnel will not come up — try another transport in
that case.

## Experimental fallback

`--with-fallback` installs a second profile (`desync`): the *correct* SNI plus a
transparent NFQUEUE desync of the ClientHello via `nfqws` (from
[zapret](https://github.com/bol-van/zapret)). Its nftables rule matches **only**
`ip daddr <WARP endpoint> tcp dport 443`, with `bypass`, so it cannot affect the
rest of the internet.

It is installed **disabled** and is not validated end-to-end on every network.
Enable manually:

```bash
sudo /usr/local/lib/warp-fallback.sh tune   # find a working desync strategy
sudo /usr/local/lib/warp-fallback.sh on     # try the desync profile (auto-rollback)
sudo /usr/local/lib/warp-fallback.sh off
```

## Compatibility

| System | Status |
|---|---|
| Omarchy, Arch, EndeavourOS, CachyOS, Garuda, Manjaro | full (pacman, Omarchy panel) |
| Debian/Ubuntu (apt), Fedora (dnf) | core works; deps installed automatically; no Omarchy panel |
| Non-systemd (OpenRC, runit, Alpine) | not supported |
| Architectures | usque: amd64/arm64; byedpi: x86_64/aarch64; fallback: x86_64 |

Without `systemd-resolved`, DNS is not routed through the tunnel via
`resolvectl` (it still resolves, but through the ISP resolver).

## Security

- `/etc/usque/config.json` holds the device keys and is mode `600`.
- The polkit rule grants one user permission to manage exactly
  `warp-tunnel.service`.
- No system-wide proxy variables are set; routing is a normal default route on a
  TUN device.

## Credits

- [usque](https://github.com/Diniboy1123/usque) — MASQUE WARP client
- [byedpi](https://github.com/hufrea/byedpi) — used for DPI-resistant registration
- [zapret](https://github.com/bol-van/zapret) — `nfqws` for the optional fallback

## License

MIT — see [LICENSE](LICENSE).
