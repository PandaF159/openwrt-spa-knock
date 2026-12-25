# OpenWrt SPA Knock

[English](README.md) | **繁體中文** | [简体中文](README.zh-CN.md)

[![Donate on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/pandaf159)

用 **fwknop SPA**（Single Packet Authorization，單包授權）在 OpenWrt 上隱藏運行於內網主機上的自架 TCP 服務（密碼庫、NAS 管理後台、家居自動化……）：服務埠平時對互聯網關閉，只有持有 SPA 密鑰的裝置敲門後，才暫時對該來源 IP 開放。

> **測試狀態：** 這是作者在自己 OpenWrt 路由器（fw4/nftables）上保護 Vaultwarden 的實際做法。安裝腳本**未**在全新路由器或其他 OpenWrt 版本上完整重測——執行前請先閱讀，並用流動數據驗證後才依賴它。

## 為什麼是現在

這套做法是回應 2026 年以來一連串針對自架服務的攻擊與安全公告而設。光是 Vaultwarden 就接連爆出漏洞——3 月的權限提升與 2FA 問題、5 月的撞庫防護繞過、10 月的 SSRF，11 月和 12 月又有新的安全修復版本；同期其他面向互聯網的邊界與自架系統也被實際攻擊利用。其中有些漏洞要先有已登入帳號才能利用——SPA 修不了已授權用戶的漏洞，下面的 CVE 表有準確說明。但它們全部都要先連到服務，而修補漏洞是一場競賽，慢一天都可能出事；更穩妥的預設，是掃描器根本連不到登入頁。SPA 提供的正是這一點：你不敲門，服務就像不存在一樣。

## SPA 與 Tailscale 比較

| | 這套 SPA 做法 | Tailscale |
|---|---|---|
| 公網 IP / DDNS | 需要（公網 IPv4；CGNAT 後面用不了） | 不需要——內建 NAT 穿透 |
| 客戶端 | 敲門一次，之後用原本的 App／瀏覽器；不需要長開任何客戶端 | 要裝 App 並長開 VPN（佔用手機唯一的 VPN 位置） |
| 加密 | 本身不加密——靠服務自己的 TLS | WireGuard 隧道加密全部流量 |
| 身份與權限 | 共用密鑰 + 來源 IP；同一 IP 後面的裝置共用開窗 | 每台裝置獨立身份，可按用戶／服務設 ACL |
| 無法安裝客戶端的裝置 | 也能使用——同一網絡敲門後，任何裝置都能連主機名 | 需要 subnet router，或用 Funnel（等於重新公開暴露） |
| 第三方依賴 | 無——你的密鑰、你的路由器 | Tailscale 帳號 + 協調伺服器（直連失敗時經 DERP 中繼） |
| 暴露面 | 敲門前看不到服務埠；敲門後對該 IP 開放，直到逾時 | 服務完全不在公網上 |
| 範圍 | 每次只開啟一個埠；IP 改變或逾時後要再敲門 | 整個 mesh：MagicDNS、subnet route、exit node、跨網絡漫遊 |
| 撤銷裝置 | 要換掉所有地方的共用密鑰 | 在管理後台移除該裝置即可 |

**結論：** 能長期開 Tailscale 的話，它更簡單也更強。SPA 適合不想長開 VPN、App 與 VPN／SSO 登入閘不合、或不想依賴第三方控制面的情況——代價是需要公網 IPv4，而且連線前要先敲門。

## 原理

```
手機 / 電腦                     互聯網                       OpenWrt
fwknop 客戶端  -- UDP 敲門（加密 + HMAC） ------------------>  fwknopd
                                                                | 驗證成功？
                                                                v
                                                          nft set：來源 IP
                                                          放行 3600 秒
瀏覽器 / App   -- TCP 8443 -------------------------------->  DNAT 到內網服務
```

- WAN 長期只開放 UDP 敲門埠。服務 TCP 埠**不做** port forward；掃描器只會看到 filtered（被過濾）。
- fwknopd 2.6.x 是為 iptables 而設計，但 OpenWrt fw4 用 nftables——所以腳本用 `CMD_CYCLE_OPEN` 把來源 IP 寫入 fw4 ipset，DNAT 規則只匹配 set 內的 IP，逾時自動收回。
- 只支援 IPv4。不要為服務主機名發布 AAAA 記錄；路由器在 CGNAT 後面也用不了（需要公網 IPv4）。
- 每次安裝保護一個 TCP 服務（腳本只建立一組 fwknopd access 設定）；不涵蓋 UDP 服務。只支援 fw4/nftables——舊版 iptables 的 OpenWrt 需要另一套做法。

SPA 減少的是攻擊面，**不會修補**漏洞。它的作用，是讓必須先連到服務才能利用的漏洞，難以從互聯網發動。以近年的 Vaultwarden 為例：

| CVE | 受影響版本 | 問題 | SPA 的作用 |
|---|---|---|---|
| [CVE-2024-55225](https://nvd.nist.gov/vuln/detail/CVE-2024-55225) | < 1.32.5 | 未授權冒充用戶，包括管理員 | 攻擊者連不到身份驗證端點 |
| [CVE-2026-43914](https://nvd.nist.gov/vuln/detail/CVE-2026-43914) | < 1.35.4 | Email 2FA 端點成為密碼 oracle，繞過撞庫防護（只在啟用 Email 2FA 時） | 攻擊者連不到 2FA 端點 |
| [CVE-2026-116678](https://nvd.nist.gov/vuln/detail/CVE-2026-116678) | < 1.37.0 | icon 下載器 SSRF，可打 loopback／內網地址（只在啟用內部 icon 下載時） | 攻擊者連不到 icon 端點 |

服務仍要保持更新、使用強密碼與 2FA，並關閉其他暴露的埠。如果你能長期開啟 VPN（WireGuard/Tailscale），通常會更省事。

## 安裝

先把腳本下載到路由器（SSH）。執行前先閱讀內容——不要盲目 pipe 進 shell：

```sh
wget -O openwrt-spa-setup.sh https://raw.githubusercontent.com/PandaF159/openwrt-spa-knock/v0.1.1/openwrt-spa-setup.sh
less openwrt-spa-setup.sh
```

如果 `wget` 不支援 HTTPS，改在電腦上 clone repo（`git clone https://github.com/PandaF159/openwrt-spa-knock.git`）再用 `scp` 傳過去。

然後執行，改 dummy 值或用環境變數傳入：

```sh
SPA_UDP_PORT=41234 \
SERVICE_PORT=8443 \
SERVICE_LAN_IP=192.168.10.50 \
SPA_SERVER=vault.example.com \
FW_TIMEOUT=3600 \
sh openwrt-spa-setup.sh
```

腳本會安裝官方 `fwknopd`/`fwknop` 套件、在路由器上產生密鑰（`/root/fwknop/keys.txt`，權限 600）、設定 fwknopd 與 fw4 ipset/DNAT，並寫出客戶端設定 `/root/fwknop/client.fwknoprc`。重複執行會更新同一組防火牆設定，不會重複新增。

完成後請手動確認：

- 如果腳本發現舊有的服務埠**永久** WAN forward 會直接中止——移除後再執行，否則 SPA 等於沒保護。
- DDNS 主機名指向路由器公網 IP，而且是 **DNS only**（不要 Cloudflare 橙雲代理，它無法傳送 UDP 敲門封包）。
- 服務跑在內網主機（DNAT 目標）上，不是路由器本身。

## 客戶端

把 `/root/fwknop/client.fwknoprc` 安全地複製到你的裝置（內含密鑰——絕不要 commit）。範本：[client.fwknoprc.example](client.fwknoprc.example)。

```sh
fwknop -n spa-svc -R -f 3600        # 敲門，自動偵測公網 IP
# 之後連線：https://vault.example.com:8443
```

App：Android 用 Fwknop2，或 Tasker 執行本機 `fwknop`；iPhone 用 PortGuard；Windows 用 `fwknop` CLI。LuCI（Services → Firewall Knock Daemon）可顯示密鑰 QR code；埠號與逾時設定仍須在 App 內核對。

## 驗證（用流動數據，不要用內網 Wi-Fi）

1. 未敲門：`nc -vz vault.example.com 8443` 應失敗／逾時。
2. 敲門一次，路由器上 `nft list set inet fw4 spa_allow_svc` 應見到你的公網 IP。
3. `https://vault.example.com:8443` 可連；逾時後再次不通。
4. 錯密鑰不應開窗。

在家 Wi-Fi 敲門通常不經過 WAN 介面，在內網測試無法證明任何事。內網用內部地址直連仍然可用——這是預期行為。

## 移除

```sh
wget -O openwrt-spa-uninstall.sh https://raw.githubusercontent.com/PandaF159/openwrt-spa-knock/v0.1.1/openwrt-spa-uninstall.sh
less openwrt-spa-uninstall.sh   # 先閱讀內容
sh openwrt-spa-uninstall.sh     # KEEP_KEYS=1 可保留密鑰／備份
```

它會先備份現有設定，再移除 SPA redirect／ipset／`Allow-SPA-*` 規則、停止 fwknopd、清除其 UCI 設定內的密鑰，並刪除 `/root/fwknop`。

## 絕不要 commit

`KEY_BASE64` / `HMAC_KEY_BASE64`、真實 `.fwknoprc`、真實 DDNS/IP、LuCI QR 截圖、路由器備份。每個安裝環境都要自己產生密鑰。附帶的 `.gitignore` 已涵蓋常見檔名。

## 用 AI agent 部署

下面的 prompt 是不綁定特定廠商的純文字。支援能執行終端機／SSH 的 coding agent——例如 **Claude Code、Cursor、Muse CLI、Gemini CLI、Muse、Aider**——它們可以直接幫你執行；也支援純聊天助手（ChatGPT、Claude、Gemini 等），它們會輸出指令讓你自己貼上執行。先填好你的值。**絕不要把真實 SPA 密鑰貼進任何 AI 聊天**——密鑰在路由器上產生，也只留在路由器上。

```text
請在我的 OpenWrt 路由器（fw4/nftables）上設定 fwknop SPA，把一個內網 TCP
服務藏起來不暴露在互聯網，做法參考 https://github.com/PandaF159/openwrt-spa-knock

我的值：
- OpenWrt 版本：
- SERVICE_LAN_IP：（例如 192.168.10.50）
- SERVICE_PORT：（例如 8443）
- SPA_UDP_PORT：（留空就幫我隨機選一個高位埠並明確傳入；腳本預設是 41234）
- SPA_SERVER：（我的 DDNS 主機名，DNS only）
- FW_TIMEOUT 秒：（3600）

規則：
1. 先檢查並報告：OpenWrt 版本、fw4 還是 iptables、路由器是否有公網 IPv4
   （如果在 CGNAT 後面就停下來告訴我）、以及 SERVICE_PORT 現有的永久 WAN
   forward。先給我看計劃，等我確認才改任何東西。
2. 修改前先在路由器上備份現有的防火牆／fwknopd 設定。
3. 用官方 fwknopd/fwknop 套件和該 repo 的安裝腳本；不要重寫 SPA 協議，
   不要改其他無關的防火牆規則。
4. 密鑰只在路由器上產生（權限 600）。絕不要在回覆、日誌或 commit 中
   輸出 KEY_BASE64 或 HMAC_KEY_BASE64。
5. 移除／停用 SERVICE_PORT 的任何永久 WAN forward。
6. 完成後給我：客戶端設定檔的位置（不是內容）、用流動數據驗證的步驟
   （敲門前埠關閉、敲門後開啟、逾時後再關閉、錯密鑰不開窗），以及
   還原到之前設定的 rollback 步驟。
```

## 捐助

如果這套做法幫你的服務避開了掃描器，歡迎請我喝杯咖啡。

[![Donate on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/pandaf159)

## 授權

[MIT](LICENSE)
