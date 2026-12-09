#!/bin/sh
# nicwatch.sh -- self-heal for the ESXi 6.7 ne1000 "hardware TX hang" wedge.
# https://github.com/baldwinsung/esxi67-ne1000-nicwatch
#
# Runs every minute from root's crontab (see install.sh). Acts only when BOTH:
#   - the vmkernel log shows >= HANG_THRESHOLD "TX hang detected on <NIC>"
#     lines in the last 2 minutes, and
#   - the default gateway does not answer ping.
# Escalation (state in /tmp, so a reboot starts clean):
#   check 1:            esxcli network nic down/up <NIC>
#   checks 2..N-1:      wait and watch
#   check N (default 5): graceful VM shutdown (autostart manager), then reboot.
#                        Never within MIN_UPTIME_S of boot (no reboot loops).
# Settings: nicwatch.conf next to this script (written by install.sh).
# Log: nicwatch.log next to this script (on the datastore, survives reboots).
#
# Dry run (logs what it would do, changes nothing):
#   DRYRUN=1 VMKLOG=/tmp/fake.log GW=192.0.2.1 sh nicwatch.sh

D=$(cd "$(dirname "$0")" && pwd)
# nicwatch.conf supplies defaults; values already in the environment win
# (so a one-off "GW=... sh nicwatch.sh" test works).
env_nic=${NIC:-}; env_gw=${GW:-}
[ -f "$D/nicwatch.conf" ] && . "$D/nicwatch.conf"
[ -n "$env_nic" ] && NIC=$env_nic
[ -n "$env_gw" ] && GW=$env_gw

NIC=${NIC:-vmnic0}
GW=${GW:-}
HANG_THRESHOLD=${HANG_THRESHOLD:-2}
REBOOT_AFTER_CHECKS=${REBOOT_AFTER_CHECKS:-5}
MIN_UPTIME_S=${MIN_UPTIME_S:-1200}
VMKLOG=${VMKLOG:-/var/log/vmkernel.log}
DRYRUN=${DRYRUN:-0}
LOG="$D/nicwatch.log"
ST=/tmp/nicwatch.state

date -u +%Y-%m-%dT%H:%M:%SZ > /tmp/nicwatch.lastrun   # heartbeat: proves cron runs it

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$LOG"; logger -t nicwatch "$*"; }
run() { if [ "$DRYRUN" = 1 ]; then log "DRYRUN would run: $*"; else "$@"; fi; }

if [ -z "$GW" ]; then
  GW=$(esxcli network ip route ipv4 list 2>/dev/null | awk '$1 == "default" { print $3; exit }')
fi

cutoff=$(date -u -d @$(( $(date -u +%s) - 120 )) +%Y-%m-%dT%H:%M:%S)
hangs=$(tail -n 3000 "$VMKLOG" | grep "TX hang detected on $NIC" | awk -v c="$cutoff" 'substr($1,1,19) >= c' | wc -l)

if [ "$hangs" -lt "$HANG_THRESHOLD" ]; then
  [ -f "$ST" ] && { log "recovered: fewer than $HANG_THRESHOLD TX hangs in the last 2 min (after $(cat "$ST") check(s))"; rm -f "$ST"; }
  exit 0
fi

if [ -z "$GW" ]; then
  log "saw $hangs TX hang line(s) but no default gateway is known (set GW in nicwatch.conf) -- not acting"
  exit 0
fi

if ping -c 2 -W 2 "$GW" >/dev/null 2>&1; then
  log "saw $hangs TX hang line(s) but gateway $GW answers -- not acting"
  exit 0
fi

n=$(( $(cat "$ST" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$ST"

if [ "$n" -eq 1 ]; then
  log "WEDGE: $hangs TX hangs in 2 min, gateway $GW unreachable -> nic down/up $NIC"
  run esxcli network nic down -n "$NIC"
  sleep 5
  run esxcli network nic up -n "$NIC"
  exit 0
fi

if [ "$n" -lt "$REBOOT_AFTER_CHECKS" ]; then
  log "still wedged (check $n): $hangs TX hangs in 2 min, waiting"
  exit 0
fi

up_s=$(( $(esxcli system stats uptime get) / 1000000 ))
if [ "$up_s" -lt "$MIN_UPTIME_S" ]; then
  log "still wedged (check $n) but uptime ${up_s}s < ${MIN_UPTIME_S}s -- not rebooting again; needs hands-on"
  exit 0
fi

log "still wedged after $n checks -> graceful VM shutdown, then reboot"
run vim-cmd hostsvc/autostartmanager/autostop
vms() { vim-cmd vmsvc/getallvms 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ { print $1 }'; }
i=0
while [ $i -lt 30 ]; do
  on=0
  for id in $(vms); do
    vim-cmd vmsvc/power.getstate "$id" 2>/dev/null | grep -q "Powered on" && on=$((on + 1))
  done
  [ "$on" -eq 0 ] && break
  [ "$DRYRUN" = 1 ] && break
  sleep 10; i=$((i + 1))
done
if [ "$DRYRUN" != 1 ]; then
  for id in $(vms); do
    vim-cmd vmsvc/power.getstate "$id" 2>/dev/null | grep -q "Powered on" && {
      log "VM $id still on after 300 s -> power off"
      vim-cmd vmsvc/power.off "$id" >/dev/null 2>&1
    }
  done
fi
run /sbin/auto-backup.sh
log "rebooting now"
run reboot
