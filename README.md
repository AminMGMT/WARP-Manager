<p align="center">
  <img src="img/cover.png" alt="WARP Manager" width="100%">
</p>

# WARP Manager

**Selective VPN routing for Linux VPSs, always through your fastest server.**

<p align="center">

Send only the services you choose through your own WireGuard servers (for example
every US location of Surfshark) while everything else keeps your server's public IP.

No Docker • Bash + sing-box • Zero changes to your tunnel or proxy configuration

</p>

Telegram: **@BlackProtocols**

---

> Version 3 replaces Cloudflare WARP with your own VPN servers. It is tested in
> Linux containers with real WireGuard tunnels, not yet on a real VPS with a
> commercial provider.

## Your server files

Put the WireGuard `.conf` files of the locations you want in one folder on the
server, one file per location:

```
/root/surfshark/
```

The program finds them by itself (also files you add later), and only reads the
keys, the address and the endpoint. Nothing else in a file is run.

- **Surfshark:** VPN, Manual setup, Desktop or mobile, WireGuard. Generate a key
  pair, then download the file of each location.
- Some downloaded files carry only a placeholder instead of your private key.
  Then enter the key once with `sudo wm key`.
- Use a separate key pair for each of your servers.
- Do not bring a file up with `wg-quick` yourself: that would move the whole
  server into the VPN and can cut your SSH connection.

Other WireGuard providers, or your own servers, work the same way. Set
`servers_dir=/some/folder` in `/etc/warp-manager/manager.conf` to use another folder.

## Install or upgrade

Debian/Ubuntu (or dnf-based), with systemd:

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/AminMGMT/WARP-Manager/main/setup.sh)"
```

Later, update with `sudo wm update` (or `u` in the menu).

Or from a clone of this repository:

```bash
sudo bash install.sh
```

A new install selects a few AI services (Google AI, ChatGPT, Claude, Grok,
Perplexity, Copilot). An update keeps your services, own domains and settings.

## How it works

- **Engine:** one `sing-box` process. Every server runs inside it (WireGuard), so
  there is no `wg-quick` interface, routing table or forwarding sysctl on the host.
- **Fastest server:** every 3 minutes a small web request is timed through each
  server and the quickest is used. The current one is kept unless another is more
  than 50 ms faster, so your exit IP does not jump around. "Fastest" means lowest
  delay; download speed is not measured.
- **Failover:** the server in use is checked every 30 s and left as soon as it
  stops answering. Only when none answers do the services go direct, until one
  comes back.
- **Transparent mode:** TCP 80/443 and UDP 443 (QUIC) of the server, and of VPN
  clients or proxy containers, is redirected with nftables. The redirect only
  exists while the engine is running.
- **Meta apps:** selecting Instagram, Facebook, WhatsApp or Threads also sends
  Meta's own IP ranges through the server, for connections whose domain cannot
  be read.
- **Instagram Music** (under Music) sends only Instagram's app API through the
  server: photos, reels and media stay direct. It makes Meta's apps use TCP
  instead of QUIC. Leave Instagram, Facebook, WhatsApp, Threads and All Meta
  off, or everything Meta goes through the server again.
- **IPv6:** Surfshark files carry IPv4 only. With such servers the server's and
  clients' IPv6 web connections are refused at the firewall, so apps use IPv4 at
  once.
- **SOCKS mode:** `127.0.0.1:47930`, for panels where you choose outbounds yourself.
  Set `transparent=0` in `/etc/warp-manager/manager.conf` to use only this.
- YouTube stays direct even with "All Google Services" selected.

Settings in `/etc/warp-manager/manager.conf`: `test_interval=180` (seconds between
measurements), `switch_tolerance=50` (ms; 0 always takes the fastest).

## Gemini and DNS checks

Google answers 200 even where Gemini is unavailable, so `wm gemini` reads the page
for the country Google places the connection in, directly and through the server
in use.

`wm dns` asks every public DNS server in `data/dns.conf` for `gemini.google.com`,
then opens Gemini at the address each one returned. It only reports. A normal DNS
server cannot unblock Gemini: Google decides by the address the connection comes from.

## Menu and commands

`sudo wm` opens the menu. It and the command line use the same four groups.

| Group | Menu | Command | What it does |
|---|---|---|---|
| Routing | 1 Services | `wm service list` / `on openai` / `off openai` | what goes through your server |
| | 2 Own domains | `wm domain list` / `add example.com` / `del example.com` | your own domains |
| | 3 Client traffic | `wm clients [auto\|vpn\|all\|off]` | whose traffic is redirected |
| | 4 Presets | `wm preset export` / `import CODE` | copy your choices to another server |
| Servers | 5 Server list | `wm servers` | delay of every server, and which one is in use |
| | 6 Private key | `wm key` | your private key, for files without one |
| Checks | (top of the menu) | `wm status` | engine, redirect and the server in use |
| | 7 Test services | `wm test [id or domain]` | a service, directly and through your server |
| | 8 Gemini | `wm gemini` | does Gemini open |
| | 9 DNS | `wm dns [address...]` | which DNS servers answer for Gemini |
| System | r Restart | `wm apply` | rebuild and restart (old config kept if the new one is invalid) |
| | u Update | `wm update` | get the latest version and install it |
| | x Uninstall | `wm uninstall` | remove the program (your server files stay) |

After changing something on the command line, run `wm apply`. The menu does it
by itself.

Services you define yourself go in `/etc/warp-manager/providers/<id>.conf`
(`id=`, `name=`, `domains=`, optionally `category=` for a geosite list and `url=`
for the test). Updates do not touch that folder.

## Tests

```bash
bash test/unit.sh
```

`test/e2e.sh <folder of .conf files>` installs, breaks and checks everything with
real tunnels. It is for a throwaway machine only (`WM_E2E_DISPOSABLE=1`).

---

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
