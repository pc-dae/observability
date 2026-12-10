#!/usr/bin/env bash
# Builds the otelcol-host-config MSI, the host collector's configuration for the upstream otelcol-contrib MSI, see
# otel/host/README.md. It renders the configuration from otel/host/config with windows/values.yaml and the
# environment's file, validates it with otelcol-contrib and builds the MSI with wixl, msitools' WiX compiler, in a
# Fedora container, so only helm, openssl and docker or podman are needed.
# Writes <output>/<environment>/windows/otelcol-host-config-<version>-x64.msi
set -euo pipefail

# shellcheck source=../lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib.sh"

function usage() {
  echo "Usage: $(basename "$0") [options]"
  echo "Builds the otelcol-host-config MSI"
  usage_common
}

parse_common_args usage "$@"

out="${OUTPUT_DIR}/${ENVIRONMENT}/windows"
msi="otelcol-host-config-${PKG_VERSION}-x64.msi"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${out}"

render_config windows "${work}/config.yaml"
collector_version="$(config_collector_version "${work}/config.yaml")"
validate_config windows "${work}/config.yaml"
cp "${COLLECTOR_DIR}/windows/otelcol-host-config.wxs" "${work}/"

echo "Building otelcol-host-config ${PKG_VERSION} for otelcol-contrib ${collector_version}, environment ${ENVIRONMENT}"
"$(container_cli)" run --rm -v "${work}:/build" -v "${out}:/out" -w /build "${MSI_BUILD_IMAGE}" bash -c "
  set -euo pipefail
  dnf install -y -q msitools >/dev/null 2>&1
  wixl --arch x64 -D Version=${PKG_VERSION} -D CollectorVersion=${collector_version} -D Environment=${ENVIRONMENT} \
    -o /out/${msi} otelcol-host-config.wxs
  msiinfo export /out/${msi} Property | grep -E '^(ProductName|ProductVersion|UpgradeCode)'
  msiinfo export /out/${msi} File | tail -n +4
"
write_checksums "${out}"
echo "Wrote ${out}/${msi}"
