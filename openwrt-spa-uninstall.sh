#!/bin/sh
# openwrt-spa-uninstall.sh — remove the SPA setup created by openwrt-spa-setup.sh.
# Removes the SPA-gated DNAT, ipset, Allow-SPA-* rules, stops fwknopd and
# deletes the keys. Set KEEP_KEYS=1 to keep /root/fwknop (keys + backups).
set -e

SET_NAME="${SET_NAME:-spa_allow_svc}"
REDIRECT_NAME="${REDIRECT_NAME:-spa-svc}"

command -v uci >/dev/null 2>&1 || { echo "uci not found — is this OpenWrt?" >&2; exit 1; }

# Back up current config first (contains keys if fwknopd config is included)
umask 077
BACKUP_DIR="/root/fwknop-uninstall-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"
for f in /etc/config/firewall /etc/config/fwknopd; do
  [ -f "$f" ] && cp "$f" "$BACKUP_DIR/"
done
chmod 700 "$BACKUP_DIR"
chmod 600 "$BACKUP_DIR"/* 2>/dev/null || true
echo "Config backed up to $BACKUP_DIR"

# Remove firewall sections by name: redirect, ipset, Allow-SPA-* rules.
# Collect ids first, delete after — deleting while scanning shifts nothing
# in UCI (ids are stable), but collecting first keeps the logic obvious.
IDS=$(uci show firewall | sed -n \
  -e "s/^firewall\.\([^.]*\)\.name='${REDIRECT_NAME}'$/\1/p" \
  -e "s/^firewall\.\([^.]*\)\.name='${SET_NAME}'$/\1/p" \
  -e "s/^firewall\.\([^.]*\)\.name='Allow-SPA-[0-9]*'$/\1/p")
for id in $IDS; do
  name=$(uci -q get firewall."$id".name || echo "$id")
  echo "Removing firewall section $name"
  uci delete firewall."$id"
done
uci commit firewall
/etc/init.d/firewall reload

# Stop fwknopd and clear the keys from its UCI config
if [ -x /etc/init.d/fwknopd ]; then
  /etc/init.d/fwknopd disable || true
  /etc/init.d/fwknopd stop || true
fi
if [ -f /etc/config/fwknopd ]; then
  uci -q delete fwknopd.@access[0].KEY_BASE64 || true
  uci -q delete fwknopd.@access[0].HMAC_KEY_BASE64 || true
  uci commit fwknopd || true
  chmod 600 /etc/config/fwknopd
fi

if [ "${KEEP_KEYS:-0}" = "1" ]; then
  echo "KEEP_KEYS=1: /root/fwknop left in place (keys and backups)."
else
  rm -rf /root/fwknop
  echo "Removed /root/fwknop (keys, client config, setup backups)."
fi

echo "SPA removed. The service port is no longer reachable from WAN"
echo "unless you add your own forward. Backup: $BACKUP_DIR"
