#!/usr/bin/env bash
# Builds the otelcol-host-config RPM, the host collector's configuration for the upstream otelcol-contrib RPM, see
# otel/host/README.md. It renders the configuration from otel/host/config with rhel/values.yaml and the environment's
# file, validates it with otelcol-contrib and builds the RPM with rpmbuild in a RHEL 9 UBI container, so only helm,
# openssl and docker or podman are needed. Writes <output>/<environment>/rhel/otelcol-host-config-<version>-1.noarch.rpm
set -euo pipefail

# shellcheck source=../lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib.sh"

function usage() {
  echo "Usage: $(basename "$0") [options]"
  echo "Builds the otelcol-host-config RPM"
  usage_common
}

parse_common_args usage "$@"

out="${OUTPUT_DIR}/${ENVIRONMENT}/rhel"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/SOURCES" "${work}/SPECS" "${out}"

render_config rhel "${work}/SOURCES/config.yaml"
collector_version="$(config_collector_version "${work}/SOURCES/config.yaml")"
validate_config rhel "${work}/SOURCES/config.yaml"
cp "${COLLECTOR_DIR}/rhel/10-otelcol-host.conf" "${work}/SOURCES/"
cp "${COLLECTOR_DIR}/rhel/otelcol-host-config.spec" "${work}/SPECS/"

echo "Building otelcol-host-config ${PKG_VERSION} for otelcol-contrib ${collector_version}, environment ${ENVIRONMENT}"
# The otelcol-contrib user and group don't exist in the build container, rpmbuild warns and records their names
"$(container_cli)" run --rm -v "${work}:/build" -v "${out}:/out" "${RPM_BUILD_IMAGE}" bash -c "
  set -euo pipefail
  dnf install -y -q rpm-build >/dev/null 2>&1
  rpmbuild -bb --define '_topdir /build' --define 'pkg_version ${PKG_VERSION}' \
    --define 'collector_version ${collector_version}' --define 'environment ${ENVIRONMENT}' \
    /build/SPECS/otelcol-host-config.spec 2>&1 | grep -v 'does not exist - using root' || true
  test -f /build/RPMS/noarch/otelcol-host-config-${PKG_VERSION}-1.noarch.rpm
  cp /build/RPMS/noarch/otelcol-host-config-${PKG_VERSION}-1.noarch.rpm /out/
  rpm -qpi /out/otelcol-host-config-${PKG_VERSION}-1.noarch.rpm | grep -E '^(Name|Version|Release|Summary)'
  rpm -qp --requires /out/otelcol-host-config-${PKG_VERSION}-1.noarch.rpm | grep otelcol
  rpm -qplv /out/otelcol-host-config-${PKG_VERSION}-1.noarch.rpm
"
write_checksums "${out}"
echo "Wrote ${out}/otelcol-host-config-${PKG_VERSION}-1.noarch.rpm"
