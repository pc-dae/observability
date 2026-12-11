# Installs or upgrades otelcol-contrib and the otelcol-host-config RPM on the RHEL VM, run as root by the SSM document
# in ssm.tf, which sets COLLECTOR_VERSION, CONFIG_VERSION, DNS_SUFFIX and DOWNLOAD_DIR, and has downloaded the config
# RPM to ${DOWNLOAD_DIR}/config and the forwarder's CA certificate to ${DOWNLOAD_DIR}/ca. It does nothing when the VM
# already has the versions and settings, State Manager runs it on a schedule and when the versions change. See
# Deploying to AWS in otel/host/README.md
set -euo pipefail

function log() {
  echo "otelcol-host-deploy: $*"
  logger -t otelcol-host-deploy "$*" 2>/dev/null || true
}

# aws:downloadContent's destination is a folder, or the file itself
function downloaded() {
  local path="$1" name="$2"
  if [ -f "${path}" ]; then
    echo "${path}"
  elif [ -f "${path}/${name}" ]; then
    echo "${path}/${name}"
  else
    find "${path}" -type f -name "${name}" 2>/dev/null | head -1
  fi
}

# An installed package's version, empty if it isn't installed
function installed_version() {
  if rpm -q --quiet "$1"; then
    rpm -q --qf '%{VERSION}' "$1"
  fi
}

# Writes a file if its contents changed, returns 0 if it did
function install_if_changed() {
  local source="$1" target="$2" mode="$3" owner="$4"
  if [ -f "${target}" ] && [ "$(sha256sum < "${source}")" == "$(sha256sum < "${target}")" ]; then
    return 1
  fi
  install -m "${mode}" -o "${owner%%:*}" -g "${owner##*:}" "${source}" "${target}"
}

restart=false
work="$(mktemp -d)"
trap 'rm -rf "${work}" "${DOWNLOAD_DIR}"' EXIT

# 1. otelcol-contrib, from the GitHub release, its checksum file is the hash only
installed="$(installed_version otelcol-contrib)"
if [ "${installed}" != "${COLLECTOR_VERSION}" ]; then
  log "otelcol-contrib ${installed:-not installed}, installing ${COLLECTOR_VERSION}"
  rpm_name="otelcol-contrib_${COLLECTOR_VERSION}_linux_amd64.rpm"
  url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${COLLECTOR_VERSION}/${rpm_name}"
  curl -fsSL --retry 5 -o "${work}/${rpm_name}" "${url}"
  curl -fsSL --retry 5 -o "${work}/${rpm_name}.sha256" "${url}.sha256"
  echo "$(awk '{print $1}' "${work}/${rpm_name}.sha256")  ${work}/${rpm_name}" | sha256sum -c --quiet -
  # --oldpackage, a lower version is a rollback. Its scriptlets create the otelcol-contrib user and restart the service
  rpm -U --oldpackage --replacepkgs "${work}/${rpm_name}"
  restart=true
fi

# 2. The settings only known on the VM, before the config package, its %post restarts the collector
install -d -m 0750 -o root -g otelcol-contrib /etc/otelcol-host
ca="$(downloaded "${DOWNLOAD_DIR}/ca" ca.crt)"
if [ -z "${ca}" ]; then
  log "The forwarder's CA certificate wasn't downloaded, upload it with upload-packages.sh --ca"
  exit 1
fi
if install_if_changed "${ca}" /etc/otelcol-host/ca.crt 0644 root:root; then
  log "Updated /etc/otelcol-host/ca.crt"
  restart=true
fi

token="$(curl -fsS -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 300')"
ip="$(curl -fsS -H "X-aws-ec2-metadata-token: ${token}" http://169.254.169.254/latest/meta-data/local-ipv4)"
cat > "${work}/runtime.env" <<EOF
# Written by the otelcol-host deployment, see otel/host/README.md
OTEL_MCE_DNS_SUFFIX=${DNS_SUFFIX}
OTEL_SYNTHETIC_ENDPOINT=http://${ip}:4330/v1/metrics
EOF
if install_if_changed "${work}/runtime.env" /etc/otelcol-host/runtime.env 0640 root:otelcol-contrib; then
  log "Updated /etc/otelcol-host/runtime.env"
  restart=true
fi

# 3. The config package, its %post enables and restarts the collector
installed="$(installed_version otelcol-host-config)"
if [ "${installed}" != "${CONFIG_VERSION}" ]; then
  package="$(downloaded "${DOWNLOAD_DIR}/config" "otelcol-host-config-${CONFIG_VERSION}-1.noarch.rpm")"
  if [ -z "${package}" ]; then
    log "otelcol-host-config ${CONFIG_VERSION} wasn't downloaded, upload it with upload-packages.sh"
    exit 1
  fi
  log "otelcol-host-config ${installed:-not installed}, installing ${CONFIG_VERSION}"
  rpm -U --oldpackage --replacepkgs "${package}"
  restart=false
fi

# 4. firewalld, if it runs, the synthetic prober's probes
if systemctl is-active --quiet firewalld; then
  if ! firewall-cmd --quiet --query-port=4330/tcp; then
    firewall-cmd --quiet --permanent --add-port=4330/tcp
    firewall-cmd --quiet --reload
    log "Opened port 4330/tcp"
  fi
fi

if [ "${restart}" == "true" ]; then
  log "Restarting otelcol-contrib"
  systemctl daemon-reload
  systemctl enable otelcol-contrib.service
  systemctl restart otelcol-contrib.service
elif ! systemctl is-active --quiet otelcol-contrib.service; then
  log "otelcol-contrib isn't running, starting it"
  systemctl enable --now otelcol-contrib.service
fi

# 5. Check the collector runs the host configuration and is healthy
if ! systemctl show -p ExecStart otelcol-contrib.service | grep -q -- '--config=/etc/otelcol-host/config.yaml'; then
  log "otelcol-contrib doesn't use /etc/otelcol-host/config.yaml, the drop-in is missing"
  exit 1
fi
for attempt in $(seq 1 12); do
  if curl -fsS -o /dev/null http://127.0.0.1:13133/ 2>/dev/null; then
    log "otelcol-contrib $(installed_version otelcol-contrib), otelcol-host-config $(installed_version otelcol-host-config), healthy"
    exit 0
  fi
  sleep 5
done
log "otelcol-contrib isn't healthy, see journalctl -u otelcol-contrib"
journalctl -u otelcol-contrib.service -n 30 --no-pager || true
exit 1
