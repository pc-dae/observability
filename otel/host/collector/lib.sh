#!/usr/bin/env bash
# Functions shared by build-packages.sh, rhel/build-rpm.sh, windows/build-msi.sh and upload-packages.sh, see
# otel/host/README.md. Source it, it sets:
#   REPO_ROOT:     the observability repository's root folder
#   COLLECTOR_DIR: this folder
#   CONFIG_CHART:  the host collector configuration's chart, otel/host/config
#   PKG_VERSION:   the config packages' version, this folder's VERSION file, or the --version option
#   ENVIRONMENT:   the environment the configuration is built for, environments/<name>.yaml, default for none

set -euo pipefail

COLLECTOR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${COLLECTOR_DIR}/../../.." && pwd)"
CONFIG_CHART="${REPO_ROOT}/otel/host/config"
PKG_VERSION="$(tr -d '[:space:]' < "${COLLECTOR_DIR}/VERSION")"
ENVIRONMENT=default
OUTPUT_DIR="${REPO_ROOT}/data/host-packages"
VALIDATE=true
# The container images the packages are built and validated in, RHEL 9's rpm for the RPM, Fedora's wixl for the MSI
RPM_BUILD_IMAGE="${RPM_BUILD_IMAGE:-registry.access.redhat.com/ubi9/ubi:latest}"
MSI_BUILD_IMAGE="${MSI_BUILD_IMAGE:-registry.fedoraproject.org/fedora:41}"
COLLECTOR_IMAGE_REPO="${COLLECTOR_IMAGE_REPO:-otel/opentelemetry-collector-contrib}"

function usage_common() {
  cat <<EOF
  -e, --environment <name>  Build for environments/<name>.yaml, default none, the chart's defaults
  -v, --version <version>   The package version, default the VERSION file's, ${PKG_VERSION}. The MSI needs
                            <major>.<minor>.<patch>, each part at most 255.255.65535
  -o, --output <dir>        Write the packages to <dir>/<environment>/<platform>, default ${OUTPUT_DIR}
      --skip-validate       Don't validate the rendered configuration with otelcol-contrib
  -h, --help                Show this help
EOF
}

# Parses the options common to the build scripts, usage is the calling script's usage function
function parse_common_args() {
  local usage="$1"
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -e|--environment) ENVIRONMENT="$2"; shift 2 ;;
      -v|--version) PKG_VERSION="$2"; shift 2 ;;
      -o|--output) OUTPUT_DIR="$2"; shift 2 ;;
      --skip-validate) VALIDATE=false; shift ;;
      -h|--help) "${usage}"; exit 0 ;;
      *) echo "Unknown option: $1" >&2; "${usage}" >&2; exit 1 ;;
    esac
  done
  if [[ ! "${PKG_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "The package version, ${PKG_VERSION}, must be <major>.<minor>.<patch>" >&2
    exit 1
  fi
  if [[ "${ENVIRONMENT}" != "default" && ! -f "${COLLECTOR_DIR}/environments/${ENVIRONMENT}.yaml" ]]; then
    echo "No environment file ${COLLECTOR_DIR}/environments/${ENVIRONMENT}.yaml" >&2
    exit 1
  fi
}

# The container runtime, docker or podman
function container_cli() {
  if command -v docker >/dev/null 2>&1; then
    echo docker
  elif command -v podman >/dev/null 2>&1; then
    echo podman
  else
    echo "docker or podman is required to build the packages" >&2
    exit 1
  fi
}

# Renders the configuration for a platform, rhel or windows, to a file
# Usage: render_config <platform> <output file>
function render_config() {
  local platform="$1" output="$2"
  local env_args=()
  if [[ "${ENVIRONMENT}" != "default" ]]; then
    env_args=(-f "${COLLECTOR_DIR}/environments/${ENVIRONMENT}.yaml")
  fi
  helm dependency build "${CONFIG_CHART}" >/dev/null
  # The template's output starts with the --- separator and a # Source comment
  helm template otelcol-host "${CONFIG_CHART}" -f "${COLLECTOR_DIR}/${platform}/values.yaml" ${env_args[@]+"${env_args[@]}"} \
    --set-string packageVersion="${PKG_VERSION}" --set-string environment="${ENVIRONMENT}" \
    --show-only templates/collector.yaml | sed -e '1,2{/^---$/d;/^# Source:/d;}' > "${output}"
}

# The otelcol-contrib version a rendered configuration is for, from its header
function config_collector_version() {
  sed -n 's/^# collectorVersion: *//p' "$1" | head -1
}

# Validates a rendered configuration with the otelcol-contrib image of the version it is for. The Windows Event Log
# receiver can only be built on Windows, so a Windows configuration's are replaced with journald receivers, everything
# else is validated as is
# Usage: validate_config <platform> <config file>
function validate_config() {
  local platform="$1" config="$2" version dir ca cli
  if [[ "${VALIDATE}" != "true" ]]; then
    echo "Not validating ${config}"
    return 0
  fi
  version="$(config_collector_version "${config}")"
  cli="$(container_cli)"
  dir="$(mktemp -d)"
  if [[ "${platform}" == "windows" ]]; then
    sed -E -e 's#windows_event_log/([a-z]+)#journald/\1#g' -e 's#^([[:space:]]+)channel: .*#\1directory: /var/log/journal#' \
      -e '/^[[:space:]]+start_at: end$/d' "${config}" > "${dir}/config.yaml"
  else
    cp "${config}" "${dir}/config.yaml"
  fi
  # The forwarder's CA file must exist, any PEM certificate will do
  ca="$(sed -n "s/^ *ca_file: *'\{0,1\}\([^']*\)'\{0,1\}$/\1/p" "${config}" | head -1)"
  local ca_args=()
  if [[ -n "${ca}" ]]; then
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "${dir}/ca.key" -out "${dir}/ca.crt" -days 1 \
      -subj "/CN=otelcol-host-validate" >/dev/null 2>&1
    chmod 0644 "${dir}/ca.crt"
    if [[ "${platform}" == "windows" ]]; then
      # A Windows path isn't one in the Linux container
      sed -i.bak "s#^\( *\)ca_file: .*#\1ca_file: '/cfg/ca.crt'#" "${dir}/config.yaml"
    else
      ca_args=(-v "${dir}/ca.crt:${ca}:ro")
    fi
  fi
  echo "Validating ${config} with ${COLLECTOR_IMAGE_REPO}:${version}"
  if ! "${cli}" run --rm -v "${dir}:/cfg" ${ca_args[@]+"${ca_args[@]}"} \
      -e OTEL_MCE_DNS_SUFFIX=example.com -e OTEL_SYNTHETIC_ENDPOINT=http://192.0.2.1:4330/v1/metrics \
      -e NEW_RELIC_LICENSE_KEY=validate -e SPLUNK_HEC_TOKEN=validate \
      "${COLLECTOR_IMAGE_REPO}:${version}" validate --config=/cfg/config.yaml; then
    echo "${config} is not valid for otelcol-contrib ${version}" >&2
    rm -rf "${dir}"
    return 1
  fi
  rm -rf "${dir}"
}

# Writes the SHA256SUMS file in a package folder
function write_checksums() {
  local dir="$1"
  (cd "${dir}" && find . -maxdepth 1 -type f ! -name SHA256SUMS -exec basename {} \; | sort \
    | xargs shasum -a 256 > SHA256SUMS)
}
