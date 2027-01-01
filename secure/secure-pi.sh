#!/bin/bash
# Closes port 111 and switches on automatic system and Suricata rule updates.
# Run on the Pi with sudo, from a folder holding the files listed below.
# Safe to run again.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

OTEL=otelcol-contrib
UPDATE=suricata-rules-update

[ "$EUID" -eq 0 ] || { echo "Run this with sudo."; exit 1; }
for f in 52pi-sensor $UPDATE.service $UPDATE.timer; do
  [ -f "$f" ] || { echo "Missing file: $f"; exit 1; }
done
command -v suricata-update >/dev/null || { echo "Install Suricata first."; exit 1; }

echo "== Checking the settings"
# A broken file in apt.conf.d would stop apt from working at all.
apt-config -c ./52pi-sensor dump >/dev/null
systemd-analyze verify "./$UPDATE.service" "./$UPDATE.timer"

echo "== Closing port 111"
if [ -n "$(findmnt -rn -t nfs,nfs4 || true)" ]; then
  echo "This Pi uses an NFS network share, which may need port 111. Stopping."; exit 1
elif systemctl cat rpcbind.socket >/dev/null 2>&1; then
  systemctl disable --now rpcbind.socket rpcbind.service
fi

echo "== Switching on automatic system updates"
install -m 644 52pi-sensor /etc/apt/apt.conf.d/52pi-sensor
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends unattended-upgrades

echo "== Switching on nightly Suricata rule updates"
install -m 644 -t /etc/systemd/system "$UPDATE.service" "$UPDATE.timer"
systemctl daemon-reload
systemctl enable --now "$UPDATE.timer"

echo "== Updating the rules once now (1 to 2 minutes)"
systemctl start "$UPDATE.service" || true
# Suricata counts as started before its rules are loaded.
for i in $(seq 1 60); do
  grep -q rules_loaded <<<"$(suricatasc -c ruleset-stats 2>/dev/null)" && break
  sleep 2
done

echo "== Checking"
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "ok:   $1"; else echo "FAIL: $1"; fail=1; fi; }
check "Port 111 is closed"                   "[ -z \"\$(ss -Hltun 'sport = :111')\" ]"
check "Port 111 stays closed after restarts" "! systemctl is-enabled rpcbind.socket && ! systemctl is-enabled rpcbind.service"
check "Automatic updates are scheduled"      "systemctl is-active apt-daily.timer && systemctl is-active apt-daily-upgrade.timer"
check "Automatic updates cover both sources" "out=\"\$(unattended-upgrade --dry-run --verbose 2>&1)\" && grep -q 'label=Debian-Security' <<<\"\$out\" && grep -q 'Raspberry Pi Foundation' <<<\"\$out\""
check "Rule updates are scheduled"           "systemctl is-active $UPDATE.timer"
check "Today's rule update worked"           "[ \"\$(systemctl show -P Result $UPDATE.service)\" = success ]"
check "Suricata loaded its rules"            "grep -qE 'rules_loaded\W+[1-9][0-9]{3,}' <<<\"\$(suricatasc -c ruleset-stats)\""
check "Pi-hole is still running"             "systemctl is-active pihole-FTL"
check "Collector is still running"           "systemctl is-active $OTEL"
[ -e /run/reboot-required ] && echo "info: an installed update needs a restart of the Pi"

[ "$fail" -eq 0 ] && echo "OK: the Pi is secured" \
  || { echo "FINISHED WITH PROBLEMS: see the FAIL lines above."; exit 1; }
