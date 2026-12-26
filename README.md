<p align="center">
  <img src="img/cover.png" alt="WARP Manager" width="100%">
</p>

# WARP Manager

**Selective Cloudflare WARP routing for Linux VPSs.**

<p align="center">

Route only the services you choose through Cloudflare WARP while everything else keeps your
server's public IP.

No Docker • Bash + sing-box • Zero changes to your tunnel or proxy configuration

</p>

Telegram: **@BlackProtocols**

---

> Version 2 is new. It is tested in a Linux container with a real WARP tunnel,
> not yet on a real VPS.

## Install or upgrade

Debian/Ubuntu (or dnf-based), with systemd:

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/AminMGMT/WARP-Manager/main/setup.sh)"
```

Or from a clone of this repository:

```bash
sudo bash install.sh
```

A new install selects a few AI services (Google AI, ChatGPT, Claude, Grok,
Perplexity, Copilot). Run the same command again to update.

On a version 1 server this keeps your services, own domains, settings and WARP
account. Version 1 is stopped only after the new config has passed its check, and
its code is left in `/opt/warp-manager.v1`.

## How it works

- **Engine:** one `sing-box` process. WARP runs inside it (WireGuard), so there is no
  `wg-quick` interface, routing table or forwarding sysctl on the host.
- **Accounts:** two by default. A health check every 30 s moves to another account
  when the current one stops working, and to `direct` when none works.
- **Transparent mode:** TCP 80/443 and UDP 443 of the server, and of VPN clients or
  proxy containers, is redirected with nftables. QUIC of routed services is refused
  so apps fall back to TCP. The redirect only exists while the engine is running.
- **SOCKS mode:** `127.0.0.1:47930`, for panels where you choose outbounds yourself.
  Set `transparent=0` in `/etc/warp-manager/manager.conf` to use only this.

## Gemini check

A WARP exit is only good if `gemini.google.com` really opens through it. Google
answers 200 even where Gemini is unavailable, so the page is read for its
availability flag. After installing, and every 10 minutes after that:

1. the accounts already loaded are tested, and the one that opens Gemini is used;
2. if none does, other endpoints are tried for the idle accounts;
3. then up to 3 new accounts are registered and tested.

Candidates are tested in a second, short-lived engine, so traffic is not touched
until a working one is found. A full search runs at most every 6 hours. If nothing
opens Gemini, the current account stays in use for the other services.

A search is not guaranteed to succeed: Cloudflare gives WARP an address placed
near the server, so Google may see every exit in the same country.

Settings in `/etc/warp-manager/manager.conf`: `gemini_gate=0` turns it off,
`gemini_new_accounts=0` stops it from registering accounts.

## DNS check

`wm dns` asks every public DNS server in `data/dns.conf` for `gemini.google.com`,
then opens Gemini at the address each one returned, directly and through the
current WARP account. It reports response time, answer and result, and changes
nothing on the server. `wm dns <address>` tests a server of your choice.

A normal DNS server cannot unblock Gemini: Google decides by the address the
connection comes from. Only a proxying "smart DNS" would change the result.

## Commands

`sudo wm` opens the menu.

| Command | What it does |
|---|---|
| `wm status` | engine, redirect, each account |
| `wm service on openai` / `off` | select a service (then `wm apply`) |
| `wm domain add example.com` | your own domain |
| `wm test` | each selected service, direct vs WARP |
| `wm test --apply` | move the ones that work directly off WARP |
| `wm route openai warp` | pin a service (`auto`, `warp`, `direct`) |
| `wm gemini` | does Gemini open directly and through each account |
| `wm gemini find` | search for a WARP exit that opens it |
| `wm dns [address...]` | which DNS servers answer for Gemini, and does it open |
| `wm rotate` | next working account (new exit) |
| `wm account add` / `remove 2` / `import FILE` | manage accounts |
| `wm license KEY` | WARP+ key |
| `wm preset export` / `import CODE` | copy your choices to another server |

Services you define yourself go in `/etc/warp-manager/providers/<id>.conf`
(`id=`, `name=`, `domains=`, optionally `category=` for a geosite list and `url=`
for the test). Updates do not touch that folder.

## What the service test can and cannot tell

It requests the service's front page both ways and reports refusals (403/451),
timeouts and "not available in your region" redirects. It cannot see a block that
only appears after sign-in, and some sites refuse any script (both columns show
403: "unclear", stays on WARP). If a service you moved to direct misbehaves, pin it:
`wm route <id> warp`.

WARP does not let you choose a country.

## Tests

```bash
bash test/unit.sh
```

`test/e2e.sh` installs, breaks and checks everything with a real tunnel. It is for a
throwaway machine only (`WM_E2E_DISPOSABLE=1`).

## Not ported from version 1

Automatic periodic restart, the QUIC mode switch, country-based IP rotation, the
diagnose screen and the in-menu updater.

---

## Acknowledgements

WARP account registration is powered by [wgcf](https://github.com/ViRb3/wgcf).

## Support

If WARP Manager helps you, a star or a small tip is appreciated. 🙏

Telegram channel: **@BlackProtocols**

| Coin | Address |
|------|---------|
| Tron (TRX) | `TTzuUAtsEsrLgNpFVLNTyLVJVRRFNWESYc` |
| USDT (BEP20) | `0xc112AE9bfF7c59dEcFb34E988A397848D3093E82` |
| Toncoin (TON) | `UQD9g40QubAICJ6zPqegtCY7s-joMx2DB8aIqA0xF1aHoCDs` |

## License

Copyright © 2026 Amin Mohammadi (AminMGMT). Released under the MIT License — see
[LICENSE](LICENSE) and [NOTICE](NOTICE).
