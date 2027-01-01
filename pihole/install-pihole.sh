#!/bin/bash
# Installs Pi-hole on the Pi and connects its DNS log to the Collector.
# Run there with sudo, from a folder holding pi-sensor.conf and config.yaml.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

VERSION=v6.7
COMMIT=f961c0b318cbfdb2e3e628e2f60c35952a915968
IFACE=wlan0
OTEL=otelcol-contrib

[ "$EUID" -eq 0 ] || { echo "Run this with sudo."; exit 1; }
for f in pi-sensor.conf config.yaml; do
  [ -f "$f" ] || { echo "Missing file: $f"; exit 1; }
done
[ -f "/etc/$OTEL/secrets.env" ] || { echo "Install the Collector first."; exit 1; }

echo "== Checking the new Collector config"
( set -a; . "/etc/$OTEL/secrets.env"; set +a; "$OTEL" validate --config config.yaml )

echo "== Pinning Pi-hole's settings"
install -D -m 644 pi-sensor.conf /etc/systemd/system/pihole-FTL.service.d/pi-sensor.conf
systemctl daemon-reload

if [ -f /etc/pihole/pihole.toml ]; then
  echo "== Pi-hole is already installed, skipping its installer"
else
  echo "== Fetching the Pi-hole $VERSION installer"
  SRC=$(mktemp -d)
  trap 'rm -rf "$SRC"' EXIT
  git clone -q --depth 1 --branch "$VERSION" -c advice.detachedHead=false \
    https://github.com/pi-hole/pi-hole.git "$SRC/pi-hole"
  [ "$(git -C "$SRC/pi-hole" rev-parse HEAD)" = "$COMMIT" ] \
    || { echo "The installer is not the version that was reviewed. Stopping."; exit 1; }
  bash "$SRC/pi-hole/automated install/basic-install.sh"
fi
systemctl restart pihole-FTL

echo "== Letting the Collector read the DNS log, and nothing else of Pi-hole's"
LOGS=/var/log/pihole
setfacl -m "u:$OTEL:rx" "$LOGS"
setfacl -d -m "u:$OTEL:r" "$LOGS"        # for new files after the daily log rotation
[ -f "$LOGS/pihole.log" ] && setfacl -m "u:$OTEL:r" "$LOGS/pihole.log"

echo "== Updating the Collector"
cp -p "/etc/$OTEL/config.yaml" "/etc/$OTEL/config.yaml.previous"
install -m 644 config.yaml "/etc/$OTEL/config.yaml"
systemctl restart "$OTEL"

echo "== Checking"
sleep 6
IP=$(ip -4 -o addr show "$IFACE" | awk '{split($4,a,"/"); print a[1]; exit}')
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "ok:   $1"; else echo "FAIL: $1"; fail=1; fi; }
check "Pi-hole service is running"        "systemctl is-active --quiet pihole-FTL"
check "Collector service is running"      "systemctl is-active --quiet $OTEL"
check "Pi-hole answers on $IP"            "dig +time=3 +tries=2 +short @$IP example.com | grep -q ."
check "USB DNS is still running"          "ss -lnu | grep -q '10.12.194.1:53'"
check "Collector can read the DNS log"    "setpriv --reuid=$OTEL --regid=$OTEL --init-groups head -c1 $LOGS/pihole.log"

echo "== Choose a password for Pi-hole's web page (replaces the random one above)"
pw=0
for try in 1 2 3; do
  if pihole setpassword; then pw=1; break; fi
done
[ "$pw" -eq 1 ] || echo "Password NOT changed. Set it later with: sudo pihole setpassword"

[ "$fail" -eq 0 ] && echo "OK: Pi-hole is ready at http://$IP/admin" \
  || { echo "FINISHED WITH PROBLEMS: see the FAIL lines above."; exit 1; }
