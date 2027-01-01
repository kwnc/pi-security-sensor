#!/bin/bash
# Installs the Collector on the Pi. Run there with sudo, from a folder holding:
#   the .deb package, config.yaml, secrets.env, pi-sensor.conf
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

VERSION=0.167.0
SHA256=ad0588e2234122f28447cf8c7c536e618f88b06140fbe7b815cefad452a7b598
DEB="otelcol-contrib_${VERSION}_linux_arm64.deb"
SVC=otelcol-contrib

[ "$EUID" -eq 0 ] || { echo "Run this with sudo."; exit 1; }
for f in "$DEB" config.yaml secrets.env pi-sensor.conf; do
  [ -f "$f" ] || { echo "Missing file: $f"; exit 1; }
done

echo "== Checking and installing the package"
echo "$SHA256  $DEB" | sha256sum -c -
dpkg -i "$DEB"
# The package starts the service with a default config that opens ports. Stop it now.
systemctl stop "$SVC"

echo "== Installing config, secrets and service settings"
usermod -aG systemd-journal "$SVC"
install -m 644 config.yaml "/etc/$SVC/config.yaml"
install -m 600 secrets.env "/etc/$SVC/secrets.env"
install -D -m 644 pi-sensor.conf "/etc/systemd/system/$SVC.service.d/pi-sensor.conf"

echo "== Starting the service"
systemctl daemon-reload
systemctl restart "$SVC"
sleep 8
if ! systemctl is-active --quiet "$SVC"; then
  echo "FAILED to start. Last log lines:"
  journalctl -u "$SVC" -n 30 --no-pager
  exit 1
fi
rm -f secrets.env
echo "OK: running, and set to start at boot. The spare copy of the secrets was removed."
