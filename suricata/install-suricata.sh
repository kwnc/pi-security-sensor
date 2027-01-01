#!/bin/bash
# Installs Suricata on the Pi and connects its alerts to the Collector.
# Run there with sudo, from a folder holding the files listed below.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

OTEL=otelcol-contrib
LOGS=/var/log/suricata

[ "$EUID" -eq 0 ] || { echo "Run this with sudo."; exit 1; }
for f in pi-sensor.yaml pi-sensor.rules pi-sensor.conf disable.conf config.yaml; do
  [ -f "$f" ] || { echo "Missing file: $f"; exit 1; }
done
[ -f "/etc/$OTEL/secrets.env" ] || { echo "Install the Collector first."; exit 1; }

echo "== Checking the new Collector config"
( set -a; . "/etc/$OTEL/secrets.env"; set +a; "$OTEL" validate --config config.yaml )

echo "== Installing Suricata's settings, then the package"
# Settings go first, because the package starts the service straight away.
install -D -m 644 -t /etc/suricata pi-sensor.yaml pi-sensor.rules disable.conf
install -D -m 644 pi-sensor.conf /etc/systemd/system/suricata.service.d/pi-sensor.conf
apt-get update -qq
apt-get install -y -qq --no-install-recommends suricata suricata-update

echo "== Downloading detection rules (about a minute)"
suricata-update --no-reload 2>&1 | grep -E "Error|Warning|enabled:" || true
[ -s /var/lib/suricata/rules/suricata.rules ] || { echo "The rules were not downloaded. Stopping."; exit 1; }

echo "== Starting Suricata with the rules (about half a minute)"
systemctl daemon-reload
systemctl restart suricata

echo "== Letting the Collector read Suricata's log folder"
setfacl -m "u:$OTEL:rx" "$LOGS"
setfacl -d -m "u:$OTEL:r" "$LOGS"
for i in $(seq 1 20); do [ -f "$LOGS/eve.json" ] && break; sleep 1; done
setfacl -m "u:$OTEL:r" "$LOGS/eve.json"

echo "== Updating the Collector"
cp -p "/etc/$OTEL/config.yaml" "/etc/$OTEL/config.yaml.previous"
install -m 644 config.yaml "/etc/$OTEL/config.yaml"
systemctl restart "$OTEL"

echo "== Waiting for Suricata to finish loading (up to 2 minutes)"
# The service counts as started before the rules are loaded.
for i in $(seq 1 60); do
  grep -q rules_loaded <<<"$(suricatasc -c ruleset-stats 2>/dev/null)" && break
  sleep 2
done

echo "== Checking"
sleep 6
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "ok:   $1"; else echo "FAIL: $1"; fail=1; fi; }
check "Suricata service is running"       "systemctl is-active --quiet suricata"
check "Suricata loaded its rules"         "grep -qE 'rules_loaded\W+[1-9][0-9]{3,}' <<<\"\$(suricatasc -c ruleset-stats)\""
check "Suricata watches wlan0"            "grep -qE 'ifaces.*wlan0|:wlan0 .*uricata' <<<\"\$(suricatasc -c iface-list; ss -0np)\""
check "Collector service is running"      "systemctl is-active --quiet $OTEL"
check "Collector can read the alert log"  "setpriv --reuid=$OTEL --regid=$OTEL --init-groups test -r $LOGS/eve.json"
check "Pi-hole is still running"          "systemctl is-active --quiet pihole-FTL"
free -m | awk '/Mem/{print "info: memory available: "$7" MB"}'

[ "$fail" -eq 0 ] && echo "OK: Suricata is running" \
  || { echo "FINISHED WITH PROBLEMS: see the FAIL lines above."; exit 1; }
