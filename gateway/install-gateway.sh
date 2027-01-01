#!/bin/bash
# Installs the gateway Collector on the Pi and sends the Pi's events through it.
#   sudo ./install-gateway.sh          install or update
#   sudo ./install-gateway.sh undo     send straight to Elastic again
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

PI=otelcol-contrib
GW=otelcol-gateway
DROPIN=/etc/systemd/system/$PI.service.d/pi-to-gateway.conf
PIHOLE=192.168.1.50

[ "$EUID" -eq 0 ] || { echo "Run this with sudo."; exit 1; }

direct() {
  rm -f "$DROPIN"
  systemctl daemon-reload
  systemctl restart $PI
}

if [ "${1:-}" = undo ]; then
  direct
  echo "Waiting for the gateway to send what it still has (1 to 2 minutes)"
  sleep 65   # lookups waiting to be merged are not in the queue yet
  for i in $(seq 1 12); do
    sleep 5
    left=$(curl -s --max-time 4 http://127.0.0.1:8889/metrics | awk '/^otelcol_exporter_queue_size[{]/ {s+=$NF} END {printf "%.0f", s}')
    [ "${left:-0}" -ne 0 ] || break
  done
  [ "${left:-0}" -eq 0 ] || { echo "The gateway still has events waiting, so it stays on. Run this again later."; exit 1; }
  systemctl disable --now $GW
  echo "OK: the Pi sends straight to Elastic again"
  exit 0
fi

for f in config.yaml pi-to-gateway.yaml pi-to-gateway.conf $GW.service; do
  [ -f "$f" ] || { echo "Missing file: $f"; exit 1; }
done
[ -f /etc/$PI/secrets.env ] || { echo "Install the Collector first."; exit 1; }

echo "== Checking the settings"
( set -a; . /etc/$PI/secrets.env; set +a
  $PI validate --config config.yaml
  $PI validate --config /etc/$PI/config.yaml --config pi-to-gateway.yaml )

echo "== Installing and starting the gateway"
install -D -m 644 config.yaml /etc/$GW/config.yaml
install -m 644 $GW.service /etc/systemd/system/$GW.service
systemctl daemon-reload
systemctl enable --quiet $GW
systemctl restart $GW
for i in $(seq 1 20); do
  [ -z "$(ss -Hltn 'sport = :4317')" ] || break
  sleep 1
done
if [ -z "$(ss -Hltn 'sport = :4317')" ]; then
  echo "The gateway did not start, so the Pi's Collector was left alone. Last log lines:"
  journalctl -u $GW -n 20 --no-pager
  systemctl disable --now $GW
  exit 1
fi

echo "== Sending the Pi's events through the gateway"
install -m 644 pi-to-gateway.yaml /etc/$PI/pi-to-gateway.yaml
install -D -m 644 pi-to-gateway.conf "$DROPIN"
systemctl daemon-reload
systemctl restart $PI
sleep 8
if ! systemctl is-active --quiet $PI; then
  echo "The Pi's Collector did not start with the gateway. Going back to the old way."
  direct; exit 1
fi

# One of the gateway's own counters, added up. 0 if it does not exist yet.
metric() {
  { curl -s --max-time 4 http://127.0.0.1:8889/metrics || true; } |
    awk -v m="otelcol_$1{" 'index($0,m)==1 {s+=$NF} END {printf "%.0f", s}'
}

echo "== Waiting for the first merged lookups (up to 2 minutes)"
for i in $(seq 1 6); do dig +tries=1 +time=2 @$PIHOLE gateway-check.invalid A >/dev/null 2>&1 || true; done
for i in $(seq 1 24); do
  [ "$(metric exporter_sent_log_records)" -eq 0 ] || break
  sleep 5
done

echo "== Checking"
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "ok:   $1"; else echo "FAIL: $1"; fail=1; fi; }
got=$(metric receiver_accepted_log_records); sent=$(metric exporter_sent_log_records)
check "Gateway is running and starts at boot"       "systemctl is-active $GW && systemctl is-enabled $GW"
check "Only this machine can reach the gateway"     "! ss -Hltn 'sport = :4317' | grep -qvF '127.0.0.1:4317'"
check "The Pi's Collector sends to the gateway"     "[ $got -gt 0 ]"
check "The gateway sends logs to Elastic"           "[ $sent -gt 0 ]"
check "The gateway sends metrics to Elastic"        "[ $(metric exporter_sent_metric_points) -gt 0 ]"
check "Elastic refused nothing"                     "[ $(metric exporter_send_failed_log_records) -eq 0 ]"
check "Pi-hole and Suricata are still running"      "systemctl is-active pihole-FTL && systemctl is-active suricata"
free -m | awk '/Mem/{print "info: memory available: "$7" MB"}'

[ "$fail" -eq 0 ] && echo "OK: the gateway is running" \
  || { echo "FINISHED WITH PROBLEMS: see the FAIL lines above. To go back: sudo $0 undo"; exit 1; }
