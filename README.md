# OpenWrt SPA Knock

**English** | [繁體中文](README.zh-TW.md) | [简体中文](README.zh-CN.md)

[![Donate on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/pandaf159)

Hide a self-hosted TCP service running on a LAN host (password manager, NAS admin panel, home automation, …) behind **fwknop SPA** (Single Packet Authorization) on OpenWrt: the service port stays closed to the internet until a device holding the SPA keys knocks, then it opens for that source IP only, for a limited time.

> **Testing status:** This is the setup the author runs on their own OpenWrt router (fw4/nftables) to protect a Vaultwarden instance. The setup script has **not** been re-tested end-to-end on a fresh router or other OpenWrt versions — read it before running, and test from mobile data before relying on it.

## Why now

This setup was built in response to the series of attacks and security advisories affecting self-hosted services throughout 2026. Vaultwarden alone had repeated advisories — privilege-escalation and 2FA issues in March, a brute-force-protection bypass in May, an SSRF in October, and further security-fix releases in November and December — while internet-facing edge and self-hosted systems were being actively exploited elsewhere. Some of those flaws need an authenticated account first — SPA does not fix flaws that require an authorized account; the CVE table below states the claim precisely. But all of them first require reaching the service, and patching is a race you can lose by a single day; the safer default is that scanners can't reach the login page at all. That's what SPA gives you: the service simply isn't there until you knock.

## SPA vs Tailscale

| | This SPA setup | Tailscale |
|---|---|---|
| Public IP / DDNS | Required (public IPv4; fails behind CGNAT) | Not required — NAT traversal built in |
| Client | Knock once, then use the normal app or browser; no client needs to stay running | App installed and VPN kept on (uses the phone's single VPN slot) |
| Encryption | None by itself — relies on the service's TLS | WireGuard tunnel encrypts everything |
| Identity & access control | Shared key + source IP; everyone behind that IP shares the window | Per-device identity, ACLs per user/service |
| Devices that can't run a client | Works — anything that can reach the hostname after a knock from the same network | Needs a subnet router, or Funnel (which exposes it publicly again) |
| Third-party dependency | None — your keys, your router | Tailscale account + coordination servers (DERP relays if direct connection fails) |
| Exposure | Port is invisible until you knock; afterwards it is open to that IP until the timeout | Service never on the public internet at all |
| Scope | Opens one port at a time; knock again when your IP changes or the window expires | Whole mesh: MagicDNS, subnet routes, exit node, roaming across networks |
| Revoking a device | Rotate the shared key everywhere | Remove the device in the admin console |

**Verdict:** if you can keep Tailscale always on, it is simpler and stronger. SPA is the better fit when you don't want a permanent VPN, the app doesn't play well with VPN/SSO gates, or you don't want a third-party control plane — at the cost of needing a public IPv4 and knocking before you connect.

## How it works

```
Phone / PC                      Internet                     OpenWrt
fwknop client  -- UDP knock (encrypted + HMAC) ------------>  fwknopd
                                                                | valid?
                                                                v
                                                          nft set: source IP
                                                          allowed for 3600s
Browser / app  -- TCP 8443 -------------------------------->  DNAT to LAN service
```

- The WAN side permanently exposes only the UDP knock port. The service TCP port is **not** port-forwarded; to scanners it appears filtered.
- fwknopd 2.6.x expects iptables, but OpenWrt fw4 uses nftables — so the script uses `CMD_CYCLE_OPEN` to add the source IP to an fw4 ipset, and the DNAT rule only matches IPs in that set. The set timeout closes the window automatically.
- IPv4 only. Don't publish an AAAA record for the service hostname, and this won't work behind CGNAT (the router needs a public IPv4).
- One TCP service per install (the script writes a single fwknopd access stanza); UDP services are not covered. fw4/nftables only — older iptables-based OpenWrt needs a different approach.

SPA reduces the attack surface; it does **not** patch anything. What it does is make vulnerabilities that require reaching the service first hard to exploit from the internet. Recent Vaultwarden examples:

| CVE | Affected versions | Issue | Why SPA helps |
|---|---|---|---|
| [CVE-2024-55225](https://nvd.nist.gov/vuln/detail/CVE-2024-55225) | < 1.32.5 | Unauthenticated user impersonation, including administrators | Attackers cannot reach the identity endpoint |
| [CVE-2026-43914](https://nvd.nist.gov/vuln/detail/CVE-2026-43914) | < 1.35.4 | Email-2FA endpoint acts as a password oracle, bypassing brute-force protection (only when email 2FA is enabled) | Attackers cannot reach the 2FA endpoint |
| [CVE-2026-116678](https://nvd.nist.gov/vuln/detail/CVE-2026-116678) | < 1.37.0 | Icon-downloader SSRF into loopback/private addresses (only with internal icon downloading enabled) | Attackers cannot reach the icon endpoint |

Keep the service updated, use strong passwords and 2FA, and close other exposed ports. If you can keep a VPN (WireGuard/Tailscale) always on, that is usually simpler.

## Setup

First download the script onto the router (SSH). Read it before running — don't pipe it blindly into a shell:

```sh
wget -O openwrt-spa-setup.sh https://raw.githubusercontent.com/PandaF159/openwrt-spa-knock/v0.1.1/openwrt-spa-setup.sh
less openwrt-spa-setup.sh
```

No `wget` HTTPS support? Clone the repo on your PC instead (`git clone https://github.com/PandaF159/openwrt-spa-knock.git`) and `scp` the script over.

Then run it, editing the dummy values or passing them as env vars:

```sh
SPA_UDP_PORT=41234 \
SERVICE_PORT=8443 \
SERVICE_LAN_IP=192.168.10.50 \
SPA_SERVER=vault.example.com \
FW_TIMEOUT=3600 \
sh openwrt-spa-setup.sh
```

The script installs the official `fwknopd`/`fwknop` packages, generates keys on the router (`/root/fwknop/keys.txt`, mode 600), configures fwknopd and the fw4 ipset and DNAT rule, and writes a client config to `/root/fwknop/client.fwknoprc`. Re-running it updates the same firewall sections instead of duplicating them.

After it finishes, confirm manually:

- The script aborts if it finds an old **permanent** WAN forward of the service port — remove it and re-run, otherwise SPA protects nothing.
- The DDNS hostname points at the router's public IP and is **DNS only** (no Cloudflare orange-cloud proxy; it can't carry the UDP knock).
- The service runs on a LAN host (the DNAT target), not on the router itself.

## Client

Copy `/root/fwknop/client.fwknoprc` to your device securely (it contains the keys — never commit it). Template: [client.fwknoprc.example](client.fwknoprc.example).

```sh
fwknop -n spa-svc -R -f 3600        # knock, auto-detect public IP
# then connect: https://vault.example.com:8443
```

Apps: Android — Fwknop2 or Tasker running a local `fwknop`; iPhone — PortGuard; Windows — `fwknop` CLI. LuCI (Services → Firewall Knock Daemon) can show a QR code for the keys; still verify the port and timeout in the app.

## Verify (from mobile data, not your LAN Wi-Fi)

1. Before knocking: `nc -vz vault.example.com 8443` fails/times out.
2. Knock once, then on the router `nft list set inet fw4 spa_allow_svc` shows your public IP.
3. `https://vault.example.com:8443` works; after the timeout it stops working.
4. A wrong key opens nothing.

Knocking from home Wi-Fi usually doesn't pass through the WAN interface, so testing from the LAN proves nothing. LAN access via the internal address keeps working — that's expected.

## Uninstall

```sh
wget -O openwrt-spa-uninstall.sh https://raw.githubusercontent.com/PandaF159/openwrt-spa-knock/v0.1.1/openwrt-spa-uninstall.sh
less openwrt-spa-uninstall.sh   # read it first
sh openwrt-spa-uninstall.sh     # KEEP_KEYS=1 to keep keys/backups
```

It backs up the current config, removes the SPA redirect/ipset/`Allow-SPA-*` rules, stops fwknopd, clears the keys from its UCI config, and deletes `/root/fwknop`.

## Never commit

`KEY_BASE64` / `HMAC_KEY_BASE64`, real `.fwknoprc`, real DDNS/IPs, LuCI QR screenshots, router backups. Each installation must generate its own keys. The included `.gitignore` covers the usual filenames.

## Deploy with an AI agent

The prompt below is vendor-neutral plain text. It works with terminal/SSH-capable coding agents — e.g. **Claude Code, Cursor, Muse CLI, Gemini CLI, Muse, Aider** — which can run the steps for you, and with chat-only assistants (ChatGPT, Claude, Gemini, …), which will output the commands for you to paste. Fill in your values first. **Never paste real SPA keys into any AI chat** — keys are generated on the router and stay there.

```text
Set up fwknop SPA on my OpenWrt router (fw4/nftables) to hide one LAN TCP
service from the internet, following https://github.com/PandaF159/openwrt-spa-knock

My values:
- OpenWrt version:
- SERVICE_LAN_IP:        (e.g. 192.168.10.50)
- SERVICE_PORT:          (e.g. 8443)
- SPA_UDP_PORT:          (if blank, pick a random high port and pass it explicitly; the script default is 41234)
- SPA_SERVER:            (my DDNS hostname, DNS only)
- FW_TIMEOUT seconds:    (3600)

Rules:
1. First check and report: OpenWrt version, fw4 vs iptables, whether the
   router has a public IPv4 (stop and tell me if it's behind CGNAT), and
   any existing permanent WAN forward of SERVICE_PORT. Show me the plan
   and wait for my confirmation before changing anything.
2. Back up the current firewall/fwknopd config on the router before editing.
3. Use the official fwknopd/fwknop packages and the repo's setup script;
   don't reinvent the SPA protocol, and don't change unrelated firewall rules.
4. Generate keys on the router only (mode 600). Never print KEY_BASE64 or
   HMAC_KEY_BASE64 in your replies, logs, or commits.
5. Remove/disable any permanent WAN forward of SERVICE_PORT.
6. Afterwards give me: the client config location (not its contents),
   verification steps from mobile data (port closed before knock, open
   after, closed again after timeout, wrong key opens nothing), and
   rollback steps that restore the previous config.
```

## Donate

If this saved your service from the scanners, a coffee is appreciated.

[![Donate on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/pandaf159)

## License

[MIT](LICENSE)
