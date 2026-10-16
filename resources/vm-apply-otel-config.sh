#!/usr/bin/env bash
set -xeuo pipefail

VM_NAME="${1:?vm name required (e.g. vm1)}"

SRC="/mnt/hostshare/config.yaml"
CA_SRC="/mnt/hostshare/ca.crt"

echo "Hostshare contents:"
ls -la /mnt/hostshare

if [ ! -f "$SRC" ]; then
  echo "Expected config not found at $SRC (is hostshare mounted?)" >&2
  exit 1
fi

if [ ! -f "$CA_SRC" ]; then
  echo "ERROR: Expected CA not found at $CA_SRC" >&2
  exit 1
fi

if [[ $(sudo systemctl list-unit-files | grep '^otelcol-contrib.service' | wc -l) -eq 0 ]]; then
  echo "No otel collector systemd unit found (expected otelcol-contrib.service)." >&2
  echo "Available otel-related units:" >&2
  sudo systemctl list-unit-files | grep -E '^otel(col|col-contrib)\.service' || true
  exit 1
fi

OTEL_SERVICE="otelcol-contrib.service"
OTEL_CONF_DIR="/etc/otelcol-contrib"
STORAGE_DIR="/var/lib/otelcol-contrib"

echo "Using OTEL service unit: $OTEL_SERVICE"
echo "Using OTEL config dir: $OTEL_CONF_DIR"
echo "Using storage dir: $STORAGE_DIR"

sudo systemctl stop "$OTEL_SERVICE" || true

sudo install -d -m 0755 "$OTEL_CONF_DIR"
sudo cp -f "$SRC" "$OTEL_CONF_DIR/config.yaml"
sudo chmod 0644 "$OTEL_CONF_DIR/config.yaml"

sudo cp -f "$CA_SRC" "$OTEL_CONF_DIR/ca.crt"
sudo chmod 0644 "$OTEL_CONF_DIR/ca.crt"

echo "Verifying copied files..."
sudo ls -la "$OTEL_CONF_DIR" || true
sudo test -s "$OTEL_CONF_DIR/ca.crt"
sudo test -s "$OTEL_CONF_DIR/config.yaml"

OTEL_USER="$(systemctl show -p User --value "$OTEL_SERVICE" || true)"
if [ -z "$OTEL_USER" ] || [ "$OTEL_USER" = "root" ]; then
  if id otel >/dev/null 2>&1; then
    OTEL_USER="otel"
  else
    OTEL_USER="otelcol-contrib"
  fi
fi

OTEL_GROUP="$(id -gn "$OTEL_USER" 2>/dev/null || true)"
if [ -z "$OTEL_GROUP" ]; then
  OTEL_GROUP="$OTEL_USER"
fi

sudo install -d -m 0750 -o "$OTEL_USER" -g "$OTEL_GROUP" "$STORAGE_DIR"
sudo mkdir -p $STORAGE_DIR/logs $STORAGE_DIR/metrics
sudo chown -R "$OTEL_USER:$OTEL_GROUP" "$STORAGE_DIR"
sudo chmod 0750 "$STORAGE_DIR"

sudo mkdir -p /var/lib/otelcol/debug
sudo chown -R "$OTEL_USER:$OTEL_GROUP" /var/lib/otelcol/debug
sudo chmod 0750 /var/lib/otelcol/debug

echo "Starting $OTEL_SERVICE..."
sudo systemctl start "$OTEL_SERVICE"
sudo systemctl --no-pager -l status "$OTEL_SERVICE" || true
