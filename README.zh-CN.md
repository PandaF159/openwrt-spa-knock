# OpenWrt SPA Knock

[English](README.md) | [繁體中文](README.zh-TW.md) | **简体中文**

[![Donate on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/pandaf159)

用 **fwknop SPA**（Single Packet Authorization，单包授权）在 OpenWrt 上隐藏运行于内网主机上的自架 TCP 服务（密码库、NAS 管理后台、家居自动化……）：服务端口平时对互联网关闭，只有持有 SPA 密钥的设备敲门后，才暂时对该来源 IP 开放。

> **测试状态：** 这是作者在自己 OpenWrt 路由器（fw4/nftables）上保护 Vaultwarden 的实际做法。安装脚本**未**在全新路由器或其他 OpenWrt 版本上完整重测——执行前请先阅读，并用移动数据验证后再依赖它。

## 为什么是现在

这套做法是回应 2026 年以来一连串针对自架服务的攻击与安全公告而设。光是 Vaultwarden 就接连爆出漏洞——3 月的权限提升与 2FA 问题、5 月的撞库防护绕过、10 月的 SSRF，11 月和 12 月又有新的安全修复版本；同期其他面向互联网的边界与自架系统也被实际攻击利用。其中有些漏洞要先有已登录账号才能利用——SPA 修不了已授权用户的漏洞，下面的 CVE 表有准确说明。但它们全部都要先连到服务，而修补漏洞是一场竞赛，慢一天都可能出事；更稳妥的默认，是扫描器根本连不到登录页。SPA 提供的正是这一点：你不敲门，服务就像不存在一样。

## SPA 与 Tailscale 比较

| | 这套 SPA 做法 | Tailscale |
|---|---|---|
| 公网 IP / DDNS | 需要（公网 IPv4；CGNAT 后面用不了） | 不需要——内置 NAT 穿透 |
| 客户端 | 敲门一次，之后用原本的 App／浏览器；不需要长开任何客户端 | 要装 App 并长开 VPN（占用手机唯一的 VPN 位置） |
| 加密 | 本身不加密——靠服务自己的 TLS | WireGuard 隧道加密全部流量 |
| 身份与权限 | 共用密钥 + 来源 IP；同一 IP 后面的设备共用开窗 | 每台设备独立身份，可按用户／服务设 ACL |
| 无法安装客户端的设备 | 也能使用——同一网络敲门后，任何设备都能连主机名 | 需要 subnet router，或用 Funnel（等于重新公开暴露） |
| 第三方依赖 | 无——你的密钥、你的路由器 | Tailscale 账号 + 协调服务器（直连失败时经 DERP 中继） |
| 暴露面 | 敲门前看不到服务端口；敲门后对该 IP 开放，直到超时 | 服务完全不在公网上 |
| 范围 | 每次只开启一个端口；IP 改变或超时后要再敲门 | 整个 mesh：MagicDNS、subnet route、exit node、跨网络漫游 |
| 撤销设备 | 要换掉所有地方的共用密钥 | 在管理后台移除该设备即可 |

**结论：** 能长期开 Tailscale 的话，它更简单也更强。SPA 适合不想长开 VPN、App 与 VPN／SSO 登录闸不合、或不想依赖第三方控制面的情况——代价是需要公网 IPv4，而且连接前要先敲门。

## 原理

```
手机 / 电脑                     互联网                       OpenWrt
fwknop 客户端  -- UDP 敲门（加密 + HMAC） ------------------>  fwknopd
                                                                | 验证成功？
                                                                v
                                                          nft set：来源 IP
                                                          放行 3600 秒
浏览器 / App   -- TCP 8443 -------------------------------->  DNAT 到内网服务
```

- WAN 长期只开放 UDP 敲门端口。服务 TCP 端口**不做** port forward；扫描器只会看到 filtered（被过滤）。
- fwknopd 2.6.x 是为 iptables 而设计，但 OpenWrt fw4 用 nftables——所以脚本用 `CMD_CYCLE_OPEN` 把来源 IP 写入 fw4 ipset，DNAT 规则只匹配 set 内的 IP，超时自动收回。
- 只支持 IPv4。不要为服务主机名发布 AAAA 记录；路由器在 CGNAT 后面也用不了（需要公网 IPv4）。
- 每次安装保护一个 TCP 服务（脚本只建立一组 fwknopd access 设置）；不涵盖 UDP 服务。只支持 fw4/nftables——旧版 iptables 的 OpenWrt 需要另一套做法。

SPA 减少的是攻击面，**不会修补**漏洞。它的作用，是让必须先连到服务才能利用的漏洞，难以从互联网发动。以近年的 Vaultwarden 为例：

| CVE | 受影响版本 | 问题 | SPA 的作用 |
|---|---|---|---|
| [CVE-2024-55225](https://nvd.nist.gov/vuln/detail/CVE-2024-55225) | < 1.32.5 | 未授权冒充用户，包括管理员 | 攻击者连不到身份验证端点 |
| [CVE-2026-43914](https://nvd.nist.gov/vuln/detail/CVE-2026-43914) | < 1.35.4 | Email 2FA 端点成为密码 oracle，绕过撞库防护（只在启用 Email 2FA 时） | 攻击者连不到 2FA 端点 |
| [CVE-2026-116678](https://nvd.nist.gov/vuln/detail/CVE-2026-116678) | < 1.37.0 | icon 下载器 SSRF，可打 loopback／内网地址（只在启用内部 icon 下载时） | 攻击者连不到 icon 端点 |

服务仍要保持更新、使用强密码与 2FA，并关闭其他暴露的端口。如果你能长期开启 VPN（WireGuard/Tailscale），通常会更省事。

## 安装

先把脚本下载到路由器（SSH）。执行前先阅读内容——不要盲目 pipe 进 shell：

```sh
wget -O openwrt-spa-setup.sh https://raw.githubusercontent.com/PandaF159/openwrt-spa-knock/v0.1.1/openwrt-spa-setup.sh
less openwrt-spa-setup.sh
```

如果 `wget` 不支持 HTTPS，改在电脑上 clone repo（`git clone https://github.com/PandaF159/openwrt-spa-knock.git`）再用 `scp` 传过去。

然后执行，改 dummy 值或用环境变量传入：

```sh
SPA_UDP_PORT=41234 \
SERVICE_PORT=8443 \
SERVICE_LAN_IP=192.168.10.50 \
SPA_SERVER=vault.example.com \
FW_TIMEOUT=3600 \
sh openwrt-spa-setup.sh
```

脚本会安装官方 `fwknopd`/`fwknop` 软件包、在路由器上生成密钥（`/root/fwknop/keys.txt`，权限 600）、设置 fwknopd 与 fw4 ipset/DNAT，并写出客户端配置 `/root/fwknop/client.fwknoprc`。重复执行会更新同一组防火墙设置，不会重复新增。

完成后请手动确认：

- 如果脚本发现旧有的服务端口**永久** WAN forward 会直接中止——移除后再执行，否则 SPA 等于没保护。
- DDNS 主机名指向路由器公网 IP，而且是 **DNS only**（不要 Cloudflare 橙云代理，它无法传送 UDP 敲门包）。
- 服务跑在内网主机（DNAT 目标）上，不是路由器本身。

## 客户端

把 `/root/fwknop/client.fwknoprc` 安全地复制到你的设备（内含密钥——绝不要 commit）。模板：[client.fwknoprc.example](client.fwknoprc.example)。

```sh
fwknop -n spa-svc -R -f 3600        # 敲门，自动检测公网 IP
# 之后连接：https://vault.example.com:8443
```

App：Android 用 Fwknop2，或 Tasker 执行本机 `fwknop`；iPhone 用 PortGuard；Windows 用 `fwknop` CLI。LuCI（Services → Firewall Knock Daemon）可显示密钥 QR code；端口号与超时设置仍须在 App 内核对。

## 验证（用移动数据，不要用内网 Wi-Fi）

1. 未敲门：`nc -vz vault.example.com 8443` 应失败／超时。
2. 敲门一次，路由器上 `nft list set inet fw4 spa_allow_svc` 应见到你的公网 IP。
3. `https://vault.example.com:8443` 可连；超时后再次不通。
4. 错密钥不应开窗。

在家 Wi-Fi 敲门通常不经过 WAN 接口，在内网测试无法证明任何事。内网用内部地址直连仍然可用——这是预期行为。

## 移除

```sh
wget -O openwrt-spa-uninstall.sh https://raw.githubusercontent.com/PandaF159/openwrt-spa-knock/v0.1.1/openwrt-spa-uninstall.sh
less openwrt-spa-uninstall.sh   # 先阅读内容
sh openwrt-spa-uninstall.sh     # KEEP_KEYS=1 可保留密钥／备份
```

它会先备份现有设置，再移除 SPA redirect／ipset／`Allow-SPA-*` 规则、停止 fwknopd、清除其 UCI 设置内的密钥，并删除 `/root/fwknop`。

## 绝不要 commit

`KEY_BASE64` / `HMAC_KEY_BASE64`、真实 `.fwknoprc`、真实 DDNS/IP、LuCI QR 截图、路由器备份。每个安装环境都要自己生成密钥。附带的 `.gitignore` 已涵盖常见文件名。

## 用 AI agent 部署

下面的 prompt 是不绑定特定厂商的纯文字。支持能执行终端／SSH 的 coding agent——例如 **Claude Code、Cursor、Muse CLI、Gemini CLI、Muse、Aider**——它们可以直接帮你执行；也支持纯聊天助手（ChatGPT、Claude、Gemini 等），它们会输出命令让你自己粘贴执行。先填好你的值。**绝不要把真实 SPA 密钥粘贴进任何 AI 聊天**——密钥在路由器上生成，也只留在路由器上。

```text
请在我的 OpenWrt 路由器（fw4/nftables）上设置 fwknop SPA，把一个内网 TCP
服务藏起来不暴露在互联网，做法参考 https://github.com/PandaF159/openwrt-spa-knock

我的值：
- OpenWrt 版本：
- SERVICE_LAN_IP：（例如 192.168.10.50）
- SERVICE_PORT：（例如 8443）
- SPA_UDP_PORT：（留空就帮我随机选一个高位端口并明确传入；脚本默认是 41234）
- SPA_SERVER：（我的 DDNS 主机名，DNS only）
- FW_TIMEOUT 秒：（3600）

规则：
1. 先检查并报告：OpenWrt 版本、fw4 还是 iptables、路由器是否有公网 IPv4
   （如果在 CGNAT 后面就停下来告诉我）、以及 SERVICE_PORT 现有的永久 WAN
   forward。先给我看计划，等我确认才改任何东西。
2. 修改前先在路由器上备份现有的防火墙／fwknopd 设置。
3. 用官方 fwknopd/fwknop 软件包和该 repo 的安装脚本；不要重写 SPA 协议，
   不要改其他无关的防火墙规则。
4. 密钥只在路由器上生成（权限 600）。绝不要在回复、日志或 commit 中
   输出 KEY_BASE64 或 HMAC_KEY_BASE64。
5. 移除／停用 SERVICE_PORT 的任何永久 WAN forward。
6. 完成后给我：客户端配置文件的位置（不是内容）、用移动数据验证的步骤
   （敲门前端口关闭、敲门后开启、超时后再关闭、错密钥不开窗），以及
   还原到之前设置的 rollback 步骤。
```

## 捐助

如果这套做法帮你的服务避开了扫描器，欢迎请我喝杯咖啡。

[![Donate on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/pandaf159)

## 授权

[MIT](LICENSE)
