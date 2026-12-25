#!/bin/sh
# openwrt-spa-setup.sh — hide a LAN service behind fwknop SPA on OpenWrt (fw4/nftables).
# Dummy defaults below; override with env vars. Never commit your real keys.
set -e

SPA_UDP_PORT="${SPA_UDP_PORT:-41234}"        # pick your own knock port
SERVICE_PORT="${SERVICE_PORT:-8443}"          # TCP port of the protected service
SERVICE_LAN_IP="${SERVICE_LAN_IP:-192.168.10.50}"
SPA_SERVER="${SPA_SERVER:-vault.example.com}" # your DDNS hostname (DNS only, no proxy)
FW_TIMEOUT="${FW_TIMEOUT:-3600}"              # seconds the port stays open after a knock
WAN_NETWORK="${WAN_NETWORK:-wan}"
SET_NAME="${SET_NAME:-spa_allow_svc}"
REDIRECT_NAME="${REDIRECT_NAME:-spa-svc}"

# --- validate input before touching the firewall ---
is_num() { case "$1" in ''|*[!0-9]*) return 1;; *) return 0;; esac; }
for v in "$SPA_UDP_PORT" "$SERVICE_PORT" "$FW_TIMEOUT"; do
  is_num "$v" || { echo "Ports and FW_TIMEOUT must be numbers" >&2; exit 1; }
done
[ "$SPA_UDP_PORT" -ge 1 ] && [ "$SPA_UDP_PORT" -le 65535 ] || { echo "SPA_UDP_PORT out of range" >&2; exit 1; }
[ "$SERVICE_PORT" -ge 1 ] && [ "$SERVICE_PORT" -le 65535 ] || { echo "SERVICE_PORT out of range" >&2; exit 1; }
# Some libfko builds reject very large timeouts; keep the window short anyway.
[ "$FW_TIMEOUT" -ge 60 ] && [ "$FW_TIMEOUT" -le 65000 ] || { echo "FW_TIMEOUT must be 60..65000" >&2; exit 1; }
case "$SET_NAME" in *[!A-Za-z0-9_]*) echo "SET_NAME: letters, digits, underscore only" >&2; exit 1;; esac
case "$REDIRECT_NAME" in *[!A-Za-z0-9_-]*) echo "REDIRECT_NAME: letters, digits, underscore, dash only" >&2; exit 1;; esac
case "$WAN_NETWORK" in *[!A-Za-z0-9_-]*) echo "WAN_NETWORK: letters, digits, underscore, dash only" >&2; exit 1;; esac
# IPv4: four numeric octets, each 0-255
OLD_IFS=$IFS; IFS=.; set -- $SERVICE_LAN_IP; IFS=$OLD_IFS
[ "$#" -eq 4 ] || { echo "SERVICE_LAN_IP must be an IPv4 address" >&2; exit 1; }
for octet in "$@"; do
  is_num "$octet" && [ "$octet" -le 255 ] || { echo "SERVICE_LAN_IP octet out of range: $octet" >&2; exit 1; }
done
# Hostname: labels of letters/digits/dash separated by dots, no scheme/port
case "$SPA_SERVER" in
  *[!A-Za-z0-9.-]*|.*|*.|*..*|-*|*-) echo "SPA_SERVER must be a plain hostname (no scheme, port or spaces)" >&2; exit 1;;
esac

# --- environment checks, before changing anything ---
command -v nft >/dev/null 2>&1 && command -v fw4 >/dev/null 2>&1 || {
  echo "fw4/nftables not found. This script is for OpenWrt with fw4 only;" >&2
  echo "older iptables-based OpenWrt needs a different approach. Aborting." >&2
  exit 1
}
nft list table inet fw4 >/dev/null 2>&1 || {
  echo "nft table 'inet fw4' not present — is the fw4 firewall running? Aborting." >&2
  exit 1
}
command -v uci >/dev/null 2>&1 || { echo "uci not found — is this OpenWrt?" >&2; exit 1; }

# Refuse to run if the service port is already permanently exposed from WAN
# by some other rule: SPA would protect nothing. Our own SPA-gated redirect
# (same name, ipset-gated) is fine and gets updated below.
EXPOSED=$(uci show firewall 2>/dev/null | awk -v port="$SERVICE_PORT" -v ours="$REDIRECT_NAME" '
  /^firewall\.[^.]+=(redirect|rule)$/ {
    split($0, a, "."); sec=a[2]; sub(/=.*/, "", sec)
    split($0, b, "="); type[sec]=b[2]; secs[sec]=1; next
  }
  /^firewall\.[^.]+\.(name|src|src_dport|dest_port|proto|target|ipset|enabled)=/ {
    split($0, a, "."); sec=a[2]
    sub(/^firewall\.[^.]+\./, ""); split($0, b, "=")
    key=b[1]; val=substr($0, length(key)+2); gsub(/'"'"'/, "", val)
    v[sec, key]=val; secs[sec]=1
  }
  END {
    for (sec in secs) {
      if (v[sec,"name"] == ours) continue
      if (v[sec,"src"] != "wan") continue
      if (v[sec,"enabled"] == "0") continue
      if (type[sec] == "redirect" && v[sec,"src_dport"] == port && v[sec,"ipset"] == "")
        print "redirect " v[sec,"name"] " forwards wan tcp/" port " permanently"
      else if (type[sec] == "rule" && v[sec,"dest_port"] == port && v[sec,"target"] == "ACCEPT" && v[sec,"proto"] != "udp" && v[sec,"ipset"] == "")
        print "rule " v[sec,"name"] " accepts wan tcp/" port " permanently"
    }
  }')
if [ -n "$EXPOSED" ]; then
  echo "ABORT: tcp/${SERVICE_PORT} is already exposed from WAN:" >&2
  echo "$EXPOSED" >&2
  echo "Remove or disable that permanent forward first, then re-run." >&2
  exit 1
fi

# --- public IPv4 check: SPA needs the router itself on a public IPv4 ---
# Behind CGNAT or double NAT the knock never reaches this router.
# Set ALLOW_PRIVATE_WAN=1 if you know an upstream device forwards to you.
WAN_IP=""
if command -v ubus >/dev/null 2>&1; then
  WAN_IP=$(ubus call "network.interface.${WAN_NETWORK}" status 2>/dev/null \
    | sed -n 's/.*"address": *"\([0-9.]*\)".*/\1/p' | head -n 1)
fi
if [ -n "$WAN_IP" ]; then
  case "$WAN_IP" in
    10.*|192.168.*|169.254.*|127.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
      if [ "${ALLOW_PRIVATE_WAN:-0}" = "1" ]; then
        echo "WARNING: WAN address $WAN_IP is private/CGNAT; continuing because ALLOW_PRIVATE_WAN=1."
      else
        echo "ABORT: WAN address $WAN_IP is private/CGNAT — SPA knocks from the" >&2
        echo "internet cannot reach this router. Get a public IPv4 from your ISP," >&2
        echo "or set ALLOW_PRIVATE_WAN=1 if an upstream device forwards UDP/TCP to you." >&2
        exit 1
      fi
      ;;
    *) echo "WAN public IPv4: $WAN_IP" ;;
  esac
else
  echo "WARNING: could not determine WAN IPv4; make sure the router has a public IPv4 (not CGNAT)."
fi

# --- back up current config before touching it ---
umask 077
mkdir -p /root/fwknop
chmod 700 /root/fwknop
BACKUP_DIR="/root/fwknop/backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"
for f in /etc/config/firewall /etc/config/fwknopd; do
  [ -f "$f" ] && cp "$f" "$BACKUP_DIR/"
done
chmod 600 "$BACKUP_DIR"/* 2>/dev/null || true
echo "Config backed up to $BACKUP_DIR"

# --- install official packages (LuCI app is optional, for the QR code) ---
if command -v apk >/dev/null 2>&1; then
  apk update
  apk add fwknopd fwknop
  apk add luci-app-fwknopd || echo "luci-app-fwknopd not available, continuing without it"
elif command -v opkg >/dev/null 2>&1; then
  opkg update
  opkg install fwknopd fwknop
  opkg install luci-app-fwknopd || echo "luci-app-fwknopd not available, continuing without it"
else
  echo "Neither apk nor opkg found — is this OpenWrt?" >&2
  exit 1
fi

# --- generate keys on the router only, mode 600 ---
if [ ! -s /root/fwknop/keys.txt ]; then
  fwknop --key-gen > /root/fwknop/keys.txt
fi
chmod 600 /root/fwknop/keys.txt

KEY=$(sed -n 's/^KEY_BASE64:[[:space:]]*//p' /root/fwknop/keys.txt)
HMAC=$(sed -n 's/^HMAC_KEY_BASE64:[[:space:]]*//p' /root/fwknop/keys.txt)
if [ -z "$KEY" ] || [ -z "$HMAC" ]; then
  echo "KEYGEN_FAIL: could not parse /root/fwknop/keys.txt" >&2
  exit 1
fi

# --- fwknopd: on a valid knock, add the source IP to an nft set ---
# fwknopd 2.6.x expects iptables; OpenWrt fw4 uses nftables, so we open
# the port ourselves via CMD_CYCLE_OPEN and let the set timeout close it.
uci set fwknopd.@global[0].uci_enabled='1'
uci set fwknopd.@network[0].network="$WAN_NETWORK"
uci set fwknopd.@config[0].PCAP_FILTER="udp port ${SPA_UDP_PORT}"
uci set fwknopd.@access[0].SOURCE='ANY'
uci set fwknopd.@access[0].OPEN_PORTS="tcp/${SERVICE_PORT}"
uci set fwknopd.@access[0].FW_ACCESS_TIMEOUT="$FW_TIMEOUT"
uci set fwknopd.@access[0].MAX_FW_TIMEOUT="$FW_TIMEOUT"
uci set fwknopd.@access[0].REQUIRE_SOURCE_ADDRESS='Y'
uci set fwknopd.@access[0].KEY_BASE64="$KEY"
uci set fwknopd.@access[0].HMAC_KEY_BASE64="$HMAC"
uci set fwknopd.@access[0].CMD_CYCLE_OPEN="nft add element inet fw4 ${SET_NAME} { \$SRC . ${SERVICE_PORT} timeout ${FW_TIMEOUT}s }"
uci set fwknopd.@access[0].CMD_CYCLE_CLOSE='NONE'
uci commit fwknopd
chmod 600 /etc/config/fwknopd   # it contains the keys

# --- fw4: ipset + DNAT that only matches knocked source IPs ---
# Find an existing section by name so re-running updates instead of duplicating.
find_section() {  # $1=type $2=name -> section id or empty
  uci show firewall | sed -n "s/^firewall\.\([^.]*\)\.name='$2'\$/\1/p" | head -n 1
}

IPSET_ID=$(find_section ipset "$SET_NAME")
if [ -z "$IPSET_ID" ]; then
  IPSET_ID=$(uci add firewall ipset)
fi
uci set firewall."$IPSET_ID".name="$SET_NAME"
uci set firewall."$IPSET_ID".comment='SPA allow set'
uci set firewall."$IPSET_ID".family='ipv4'
uci -q delete firewall."$IPSET_ID".match || true
uci add_list firewall."$IPSET_ID".match='src_ip'
uci add_list firewall."$IPSET_ID".match='dest_port'
uci set firewall."$IPSET_ID".timeout="$FW_TIMEOUT"

REDIRECT_ID=$(find_section redirect "$REDIRECT_NAME")
if [ -z "$REDIRECT_ID" ]; then
  REDIRECT_ID=$(uci add firewall redirect)
fi
uci set firewall."$REDIRECT_ID".name="$REDIRECT_NAME"
uci set firewall."$REDIRECT_ID".src='wan'
uci set firewall."$REDIRECT_ID".dest='lan'
uci set firewall."$REDIRECT_ID".proto='tcp'
uci set firewall."$REDIRECT_ID".src_dport="$SERVICE_PORT"
uci set firewall."$REDIRECT_ID".dest_ip="$SERVICE_LAN_IP"
uci set firewall."$REDIRECT_ID".dest_port="$SERVICE_PORT"
uci set firewall."$REDIRECT_ID".target='DNAT'
uci set firewall."$REDIRECT_ID".ipset="$SET_NAME"
uci set firewall."$REDIRECT_ID".reflection='0'

# --- allow the SPA UDP packet itself to reach the router ---
# Clean up Allow-SPA-* rules left by earlier runs with a different port.
uci show firewall | sed -n "s/^firewall\.\([^.]*\)\.name='Allow-SPA-[0-9]*'$/\1/p" | while read -r old_id; do
  old_name=$(uci -q get firewall."$old_id".name)
  if [ "$old_name" != "Allow-SPA-${SPA_UDP_PORT}" ]; then
    echo "Removing stale rule $old_name"
    uci delete firewall."$old_id"
  fi
done
RULE_NAME="Allow-SPA-${SPA_UDP_PORT}"
RULE_ID=$(find_section rule "$RULE_NAME")
if [ -z "$RULE_ID" ]; then
  RULE_ID=$(uci add firewall rule)
fi
uci set firewall."$RULE_ID".name="$RULE_NAME"
uci set firewall."$RULE_ID".src='wan'
uci set firewall."$RULE_ID".proto='udp'
uci set firewall."$RULE_ID".dest_port="$SPA_UDP_PORT"
uci set firewall."$RULE_ID".target='ACCEPT'

uci commit firewall

# --- client config for your devices. Contains keys: never commit it. ---
cat > /root/fwknop/client.fwknoprc <<EOF
[spa-svc]
ACCESS                      tcp/${SERVICE_PORT}
SPA_SERVER                  ${SPA_SERVER}
SPA_SERVER_PORT             ${SPA_UDP_PORT}
KEY_BASE64                  ${KEY}
HMAC_KEY_BASE64             ${HMAC}
USE_HMAC                    Y
FW_TIMEOUT                  ${FW_TIMEOUT}
EOF
chmod 600 /root/fwknop/client.fwknoprc

/etc/init.d/firewall reload
/etc/init.d/fwknopd enable
/etc/init.d/fwknopd restart

echo "SPA UDP ${SPA_UDP_PORT} ready"
echo "Service tcp/${SERVICE_PORT} is SPA-gated to ${SERVICE_LAN_IP}"
echo "Keys: /root/fwknop/keys.txt (mode 600). Client config: /root/fwknop/client.fwknoprc"
echo "Make sure ${SPA_SERVER} is DNS-only (no CDN proxy) pointing at this router."
echo "Backup of previous config: $BACKUP_DIR"
