#!/bin/sh
# Install nicwatch on an ESXi 6.7 host. Run ON the host as root:
#
#   wget -qO- https://raw.githubusercontent.com/baldwinsung/esxi67-ne1000-nicwatch/main/install.sh | sh
#
# Options (environment variables, all optional):
#   NICWATCH_DS   datastore to keep the script + log on (default: first VMFS datastore)
#   NIC           NIC to watch (default: vmnic0)
#   GW            gateway to ping (default: detected at each run from the default route)
#   NICWATCH_SRC  local path to nicwatch.sh instead of downloading it
# Uninstall:
#   wget -qO- https://raw.githubusercontent.com/baldwinsung/esxi67-ne1000-nicwatch/main/install.sh | sh -s uninstall
#
# Safe to re-run: it updates the script and never duplicates its cron or boot lines.
set -e

REPO_RAW=https://raw.githubusercontent.com/baldwinsung/esxi67-ne1000-nicwatch/main
MARK="# esxi67-ne1000-nicwatch"
CRON=/var/spool/cron/crontabs/root
LOCAL=/etc/rc.local.d/local.sh
BUSYBOX=/usr/lib/vmware/busybox/bin/busybox

die() { echo "nicwatch install: $*" >&2; exit 1; }

# ESXi's busybox crond has NO SIGHUP handler: "kill -HUP" kills it. Restart it instead.
restart_crond() {
  kill "$(cat /var/run/crond.pid 2>/dev/null)" 2>/dev/null || true
  sleep 1
  $BUSYBOX crond
}

remove_lines() {
  # crontab: drop our line; local.sh: drop our marker line and the line after it
  sed -i '/esxi67-ne1000-nicwatch\/nicwatch.sh/d' "$CRON"
  sed -i "/^$MARK/,+1d" "$LOCAL"
}

[ -x /bin/vim-cmd ] && [ -f "$CRON" ] || die "this must run on an ESXi host, as root"

if [ "${1:-}" = uninstall ]; then
  remove_lines
  restart_crond
  /sbin/auto-backup.sh >/dev/null 2>&1 || true
  echo "nicwatch removed from cron and $LOCAL (files on the datastore were left in place)."
  exit 0
fi

vmware -v | grep -q "ESXi 6.7" || echo "warning: written for ESXi 6.7; this host runs: $(vmware -v)"

if [ -z "${NICWATCH_DS:-}" ]; then
  # first VMFS-5/6 datastore, by its readable /vmfs/volumes/<name> path
  NICWATCH_DS=$(esxcli storage filesystem list | awk '$5 ~ /^VMFS-[56]$/ { print "/vmfs/volumes/" $2; exit }')
fi
[ -n "$NICWATCH_DS" ] && [ -d "$NICWATCH_DS" ] || {
  [ -d "/vmfs/volumes/$NICWATCH_DS" ] && NICWATCH_DS="/vmfs/volumes/$NICWATCH_DS" || die "no datastore found; set NICWATCH_DS=/vmfs/volumes/<name>"
}
DIR="$NICWATCH_DS/esxi67-ne1000-nicwatch"
mkdir -p "$DIR"

if [ -n "${NICWATCH_SRC:-}" ]; then
  cp "$NICWATCH_SRC" "$DIR/nicwatch.sh"
else
  esxcli network firewall ruleset set -e true -r httpClient 2>/dev/null || true
  wget -qO "$DIR/nicwatch.sh.new" "$REPO_RAW/nicwatch.sh" || die "download failed (outbound HTTPS from the host needed, or use NICWATCH_SRC)"
  mv "$DIR/nicwatch.sh.new" "$DIR/nicwatch.sh"
fi
chmod 755 "$DIR/nicwatch.sh"

{
  echo "# nicwatch settings (written by install.sh; edit and it applies on the next run)"
  echo "NIC=${NIC:-vmnic0}"
  echo "GW=${GW:-}"
  echo "HANG_THRESHOLD=2"
  echo "REBOOT_AFTER_CHECKS=5"
  echo "MIN_UPTIME_S=1200"
} > "$DIR/nicwatch.conf"

line="* * * * * /bin/sh $DIR/nicwatch.sh"
remove_lines
echo "$line" >> "$CRON"
restart_crond

# ESXi rebuilds root's crontab at boot; local.sh (kept by auto-backup.sh) re-adds the line.
sed -i '/^exit 0$/d' "$LOCAL"
{
  echo "$MARK (re-adds the cron line at boot)"
  echo "grep -q esxi67-ne1000-nicwatch/nicwatch.sh $CRON || { echo \"$line\" >> $CRON; kill \$(cat /var/run/crond.pid); $BUSYBOX crond; }"
  echo "exit 0"
} >> "$LOCAL"

/sbin/auto-backup.sh >/dev/null 2>&1 || true

echo "nicwatch installed in $DIR"
echo "  watching: $(grep ^NIC= "$DIR/nicwatch.conf" | cut -d= -f2), gateway: ${GW:-auto (default route)}"
echo "  cron:     $(grep esxi67-ne1000-nicwatch "$CRON")"
echo "  log:      $DIR/nicwatch.log (only written when it acts)"
echo "  check it runs: cat /tmp/nicwatch.lastrun   (updates every minute)"
