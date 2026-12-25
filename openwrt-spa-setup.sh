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
case "$SERVICE_LAN_IP" in *[!0-9.]*) echo "SERVICE_LAN_IP must be an IPv4 address" >&2; exit 1;; esac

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
umask 077
mkdir -p /root/fwknop
chmod 700 /root/fwknop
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
echo "IMPORTANT: remove any old permanent WAN forward of tcp/${SERVICE_PORT},"
echo "and make sure ${SPA_SERVER} is DNS-only (no CDN proxy) pointing at this router."
