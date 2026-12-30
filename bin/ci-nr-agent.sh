#!/usr/bin/env bash

# Checks the nr-agent chart, for CI, see .github/workflows/ci.yaml:
# - renders it for Kind and OpenShift, with logs.namespaces and with the corporate proxy and CA settings, and renders
#   the upstream nri-bundle chart with each HelmRelease's values, as Flux would
# - checks the settings that keep the data sent to New Relic small: low data mode, the 40s interval, no control plane
#   scraping, newrelic-logging enabled with the EU endpoint and no Fluent Bit metrics
# - checks newrelic-logging's Fluent Bit config with fluent-bit --dry-run, the Fluent Bit version the image is built on,
#   with the New Relic output swapped for the null output, as stock Fluent Bit doesn't have it
# - runs the rendered tail input and grep filter in Fluent Bit on sample container log files and checks which lines it
#   keeps: logs.namespaces, logs.excludeNamespaces and logs.excludeLines
# - checks nri-prometheus scrapes only kube-state-metrics, for Flux's and External Secrets' status metrics, which the New
#   Relic Flux and ExternalSecret alert conditions use, keeping them in low data mode, and is off on OpenShift
# Needs helm, yq, curl, apt-get and dpkg-deb. Downloads Fluent Bit from its apt repository, without root, unless
# FLUENT_BIT is set to its path.
# Usage: bin/ci-nr-agent.sh
# Version: 1.4

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART="${ROOT}/newrelic/nr-agent"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# The Fluent Bit version the newrelic-logging image, newrelic/newrelic-fluent-bit-output, is built on
FLUENT_BIT_VERSION=5.0.9

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# Downloads Fluent Bit, and the libraries it needs that the runner image doesn't have, with apt-get as the runner's
# user, using a state directory of its own, as the CI runners can't use sudo. apt-get checks the packages against the
# repositories' signed indexes: Ubuntu's, with the system's keyring, and Fluent Bit's, packages.fluentbit.io, with its
# key. APT_CONFIG skips /etc/apt/apt.conf.d, whose docker-clean hook would clean the system's cache. The packages are
# extracted into ${WORK}/fluent-bit and the libraries found with LD_LIBRARY_PATH.
function install_fluent_bit() {
    local apt="${WORK}/apt" root="${WORK}/fluent-bit" deb
    # shellcheck disable=SC1091
    . /etc/os-release
    mkdir -p "${apt}/lists/partial" "${apt}/archives/partial" "${apt}/debs" "${root}"
    curl -sSfL --max-time 60 --retry 3 -o "${apt}/fluentbit.asc" https://packages.fluentbit.io/fluentbit.key
    {
        grep -hsE '^deb ' /etc/apt/sources.list /etc/apt/sources.list.d/*.list | grep -v packages.fluentbit.io || true
        echo "deb [signed-by=${apt}/fluentbit.asc] https://packages.fluentbit.io/${ID}/${VERSION_CODENAME} ${VERSION_CODENAME} main"
    } >"${apt}/sources.list"
    local options=(-o "Dir::State::Lists=${apt}/lists" -o "Dir::Cache::Archives=${apt}/archives"
        -o "Dir::Cache=${apt}" -o "Dir::Etc::SourceList=${apt}/sources.list" -o "Dir::Etc::SourceParts=/dev/null"
        -o Debug::NoLocking=1 -o APT::Sandbox::User="$(id -un)" -o Acquire::http::Timeout=30
        -o Acquire::https::Timeout=30 -o Acquire::Retries=3)
    echo 'Dir::Etc::Parts "/dev/null";' >"${apt}/apt.conf"
    export APT_CONFIG="${apt}/apt.conf"
    echo "Downloading Fluent Bit ${FLUENT_BIT_VERSION}"
    timeout 300 apt-get "${options[@]}" -qq update >/dev/null
    (cd "${apt}/debs" && timeout 300 apt-get "${options[@]}" -qq download "fluent-bit=${FLUENT_BIT_VERSION}" libpq5 libyaml-0-2 >/dev/null)
    for deb in "${apt}/debs"/*.deb; do
        dpkg-deb -x "${deb}" "${root}"
    done
    FLUENT_BIT="${root}/opt/fluent-bit/bin/fluent-bit"
    LD_LIBRARY_PATH="${root}/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || echo "$(uname -m)-linux-gnu")${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    export LD_LIBRARY_PATH
}

if [[ -z "${FLUENT_BIT:-}" ]]; then
    install_fluent_bit
fi
"${FLUENT_BIT}" --version | head -1

helm dependency build "${CHART}" >/dev/null

# The upstream chart, at the version the HelmRelease deploys
upstream_version="$(yq '.upstream.nri-bundle.version' "${CHART}/values.yaml")"
upstream_repo="$(yq '.upstream.nri-bundle.repository' "${CHART}/values.yaml")"
echo "Pulling nri-bundle ${upstream_version}"
timeout 300 helm pull nri-bundle --repo "${upstream_repo}" --version "${upstream_version}" --untar --untardir "${WORK}/upstream"

# Renders nr-agent with the given arguments, then the upstream chart with its HelmRelease's values, into
# ${WORK}/<name>.yaml and ${WORK}/<name>-upstream.yaml
function render() {
    local name="$1"
    shift
    echo "Checking ${name}"
    if ! helm template nr-agent "${CHART}" -n newrelic --set nri-bundle.global.cluster=ci "$@" >"${WORK}/${name}.yaml"; then
        fail "${name}: nr-agent doesn't render"
        return 1
    fi
    yq 'select(.kind == "HelmRelease") | .spec.values' "${WORK}/${name}.yaml" >"${WORK}/${name}-values.yaml"
    if ! helm template nr-agent-upstream "${WORK}/upstream/nri-bundle" -n newrelic \
        -f "${WORK}/${name}-values.yaml" >"${WORK}/${name}-upstream.yaml"; then
        fail "${name}: nri-bundle doesn't render with nr-agent's values"
        return 1
    fi
}

# The logging DaemonSet's env var
function logging_env() {
    yq "select(.kind == \"DaemonSet\" and .metadata.name == \"nr-agent-upstream-newrelic-logging\")
        | .spec.template.spec.containers[0].env[] | select(.name == \"$2\") | .value" "${WORK}/$1-upstream.yaml"
}

function fluent_bit_conf() {
    yq 'select(.kind == "ConfigMap" and .metadata.name == "nr-agent-upstream-newrelic-logging-fluent-bit-config")
        | .data["fluent-bit.conf"]' "${WORK}/$1-upstream.yaml"
}

# Checks the settings that keep the data sent to New Relic small
function check_minimal() {
    local name="$1" upstream="${WORK}/$1-upstream.yaml" value
    [[ "$(logging_env "${name}" ENDPOINT)" == "https://log-api.eu.newrelic.com/log/v1" ]] ||
        fail "${name}: newrelic-logging doesn't send to the EU endpoint: $(logging_env "${name}" ENDPOINT)"
    [[ "$(logging_env "${name}" LOW_DATA_MODE)" == "true" ]] || fail "${name}: newrelic-logging isn't in low data mode"
    [[ "$(logging_env "${name}" FLUENTBIT_METRICS_TIER)" == "none" ]] || fail "${name}: Fluent Bit's metrics are sent"
    [[ "$(logging_env "${name}" SEND_OUTPUT_PLUGIN_METRICS)" == "false" ]] || fail "${name}: the output plugin's metrics are sent"
    fluent_bit_conf "${name}" | grep -q '^    Labels         Off$' || fail "${name}: logs have the pods' labels, not the low data mode filters"
    # The kubelet and kube-state-metrics scrapers' interval
    for component in kubelet ksm; do
        value="$(yq "select(.kind == \"ConfigMap\" and .metadata.name == \"nr-agent-upstream-nrk8s-${component}\")
            | .data[\"nri-kubernetes.yml\"] | from_yaml | .interval" "${upstream}")"
        [[ "${value}" == "40s" ]] || fail "${name}: the ${component} interval is '${value}', not 40s"
    done
    if yq 'select(.kind == "DaemonSet" or .kind == "Deployment") | .metadata.name' "${upstream}" | grep -q controlplane; then
        fail "${name}: the control plane is scraped"
    fi
}

# fluent-bit --dry-run on the rendered config, with the env vars the DaemonSet sets and the null output
function dry_run() {
    local name="$1" dir="${WORK}/$1-dry-run"
    mkdir -p "${dir}"
    # The New Relic output section replaced by the null output
    fluent_bit_conf "${name}" | awk '/^\[OUTPUT\]/ {o = 1; next} o && /^$/ {o = 0; next} !o' >"${dir}/fluent-bit.conf"
    grep -q '^    Name           newrelic$' <(fluent_bit_conf "${name}") || fail "${name}: there's no New Relic output"
    printf '\n[OUTPUT]\n    Name   null\n    Match  *\n' >>"${dir}/fluent-bit.conf"
    : >"${dir}/parsers.conf"
    if ! (cd "${dir}" && timeout -k 5 30 env PATH="${WORK}/logs/*.log" LOG_LEVEL=info LOG_PARSER=cri,docker FB_DB="${dir}/fb.db" \
        K8S_BUFFER_SIZE=32k K8S_LOGGING_EXCLUDE=false CLUSTER_NAME=ci LICENSE_KEY=x ENDPOINT=https://example.com \
        LOW_DATA_MODE=true SEND_OUTPUT_PLUGIN_METRICS=false RETRY_LIMIT=5 \
        "${FLUENT_BIT}" --dry-run -c fluent-bit.conf >"${dir}/out.txt" 2>&1); then
        cat "${dir}/out.txt" >&2
        fail "${name}: fluent-bit --dry-run rejects newrelic-logging's config"
    fi
}

# The sample container log files, CRI format, /var/log/containers/<pod>_<namespace>_<container>-<id>.log
function write_logs() {
    local logs="${WORK}/logs" ts="2026-12-23T21:00:00.000000000Z"
    rm -rf "${logs}"
    mkdir -p "${logs}"
    cat >"${logs}/api-6d4f_voters_api-0123456789abcdef.log" <<EOF
${ts} stdout F keep voters info level=info msg="vote recorded"
${ts} stdout F drop voters lvl level=debug msg="cache miss"
${ts} stdout F drop voters json {"level":"debug","msg":"cache miss"}
${ts} stdout F drop voters bracket [TRACE] entering handler
${ts} stdout F drop voters logback 2026-12-23 21:00:00.000 DEBUG 1 --- [main] c.e.App : starting
${ts} stderr F keep voters error level=error msg="database unavailable"
${ts} stdout F drop voters probe 10.0.0.1 - - "GET /healthz HTTP/1.1" 200 2
${ts} stdout F drop voters scrape 10.0.0.1 - - "GET /metrics HTTP/1.1" 200 1024
${ts} stdout F keep voters request 10.0.0.1 - - "GET /api/votes HTTP/1.1" 200 64
${ts} stdout F keep voters word debugger attached for debugging
EOF
    echo "${ts} stdout F keep-all default info level=info msg=hello" >"${logs}/web-1_default_web-0123456789abcdef.log"
    echo "${ts} stdout F drop kube-system level=info msg=coredns" >"${logs}/coredns-1_kube-system_coredns-0123456789abcdef.log"
    echo "${ts} stdout F drop arc level=info msg=runner" >"${logs}/runner-1_arc-pc-dae-voters-runners_runner-0123456789abcdef.log"
    echo "${ts} stdout F drop flux level=info msg=reconciled" >"${logs}/kc-1_flux-system_manager-0123456789abcdef.log"
}

# Runs the rendered tail input and grep filter on the sample logs, and checks the lines kept are the expected ones.
# Without the Kubernetes filters, which need the API server, and with the file output
function run_filters() {
    local name="$1" expected="$2" dir="${WORK}/$1-filters" conf
    mkdir -p "${dir}"
    write_logs
    conf="$(fluent_bit_conf "${name}")"
    {
        printf '[SERVICE]\n    Flush  1\n    Log_Level  warn\n\n'
        # The input, reading the sample logs from the start, without the DB
        awk '/^\[INPUT\]/ {p = 1} /^$/ {p = 0} p' <<<"${conf}" | grep -v '^    DB ' |
            sed "s#/var/log/containers#${WORK}/logs#g"
        printf '    Read_from_Head  On\n\n'
        awk '/^\[FILTER\]/ {s = $0 "\n"; f = 1; next} f && /^$/ {if (s ~ /Name +grep/) print s; f = 0; next} f {s = s $0 "\n"}' <<<"${conf}"
        printf '[OUTPUT]\n    Name    file\n    Match   *\n    Path    %s\n    File    out.txt\n    Format  template\n    Template {log}\n' "${dir}"
    } >"${dir}/fluent-bit.conf"
    : >"${dir}/parsers.conf"
    (cd "${dir}" && timeout -k 5 8 env PATH="${PATH_GLOB:-${WORK}/logs/*.log}" LOG_PARSER=cri,docker \
        "${FLUENT_BIT}" -c fluent-bit.conf >"${dir}/fluent-bit.log" 2>&1) || true
    local kept
    kept="$(cut -d' ' -f1-3 "${dir}/out.txt" 2>/dev/null | sort | tr '\n' ',' || true)"
    if [[ "${kept}" != "${expected}" ]]; then
        cat "${dir}/fluent-bit.conf" "${dir}/fluent-bit.log" >&2
        fail "${name}: Fluent Bit kept '${kept}', expected '${expected}'"
    fi
}

# Kind, the defaults
# nri-prometheus: only the kube-state-metrics target, no autodiscovery, every metric but the Flux and External Secrets
# status metrics dropped, by an except rule, which nri-prometheus applies before any other ignore rule, so low data
# mode's own rule, which the chart adds, doesn't drop them
function check_prometheus() {
    local name="$1" config
    config="$(yq 'select(.kind == "ConfigMap" and .metadata.name == "nr-agent-upstream-nri-prometheus") | .data["config.yaml"]' \
        "${WORK}/${name}-upstream.yaml")"
    [[ -n "${config}" ]] || { fail "${name}: nri-prometheus isn't deployed"; return; }
    [[ "$(yq '.cluster_name' <<<"${config}")" == "ci" ]] || fail "${name}: nri-prometheus has no cluster_name"
    [[ "$(yq '.disable_autodiscovery' <<<"${config}")" == "true" ]] || fail "${name}: nri-prometheus discovers targets"
    [[ "$(yq -o json -I0 '[.targets[].urls[]]' <<<"${config}")" == '["http://kube-state-metrics.kube-system.svc:8080/metrics"]' ]] ||
        fail "${name}: nri-prometheus' targets aren't only kube-state-metrics"
    [[ "$(yq -o json -I0 '[.transformations[].ignore_metrics[].except // [] | .[]] | sort' <<<"${config}")" == '["externalsecrets_resource_info","gotk_resource_info"]' ]] ||
        fail "${name}: nri-prometheus doesn't keep only gotk_resource_info and externalsecrets_resource_info"
    yq -e '[.transformations[].ignore_metrics[].prefixes // [] | .[]] | any_c(. == "kube_")' <<<"${config}" >/dev/null ||
        fail "${name}: nri-prometheus has lost low data mode's ignore rule"
}

if render kind; then
    check_minimal kind
    dry_run kind
    run_filters kind "keep voters error,keep voters info,keep voters request,keep voters word,keep-all default info,"
    check_prometheus kind
fi

# OpenShift
if render crc -f "${CHART}/values-crc.yaml"; then
    check_minimal crc
    yq 'select(.kind == "Deployment") | .metadata.name' "${WORK}/crc-upstream.yaml" | grep -q nri-prometheus &&
        fail "crc: nri-prometheus is deployed, OpenShift's kube-state-metrics has no Flux or External Secrets metrics"
fi

# Only the voters namespace, the tail input's Path, which the DaemonSet's PATH env var sets
if render voters --set 'logs.namespaces={voters}'; then
    path="$(logging_env voters PATH)"
    [[ "${path}" == "/var/log/containers/*_voters_*.log" ]] || fail "voters: the tail input's Path is '${path}'"
    PATH_GLOB="${path//\/var\/log\/containers/${WORK}/logs}" \
        run_filters voters "keep voters error,keep voters info,keep voters request,keep voters word,"
fi

# No filters: every namespace's logs and every line
if render unfiltered --set 'logs.excludeNamespaces=null' --set 'logs.excludeLines=null'; then
    fluent_bit_conf unfiltered | grep -q 'Exclude_Path\|Name   grep' && fail "unfiltered: the config still has filters"
    [[ "$(logging_env unfiltered PATH)" == "/var/log/containers/*.log" ]] || fail "unfiltered: the tail input's Path changed"
fi

# The corporate proxy and CA: newrelic-logging gets the proxy env vars and the custom-ca mount
if render corp --set global.corp.proxy=true --set global.corp.certs=true; then
    [[ -n "$(logging_env corp HTTPS_PROXY)" || "$(yq 'select(.kind == "DaemonSet" and .metadata.name == "nr-agent-upstream-newrelic-logging")
        | .spec.template.spec.containers[0].env[] | select(.name == "HTTPS_PROXY") | .valueFrom.configMapKeyRef.name' \
        "${WORK}/corp-upstream.yaml")" == "proxy-config" ]] || fail "corp: newrelic-logging has no HTTPS_PROXY"
    yq 'select(.kind == "DaemonSet" and .metadata.name == "nr-agent-upstream-newrelic-logging")
        | .spec.template.spec.containers[0].volumeMounts[] | select(.name == "corp-ca") | .mountPath' \
        "${WORK}/corp-upstream.yaml" | grep -qx /etc/ssl/certs/custom-ca.crt || fail "corp: newrelic-logging has no custom-ca mount"
fi

# Logging disabled: none of it is added
if render nologs --set nri-bundle.newrelic-logging.enabled=false; then
    yq 'select(.kind == "DaemonSet") | .metadata.name' "${WORK}/nologs-upstream.yaml" | grep -q logging &&
        fail "nologs: newrelic-logging is deployed"
fi

if ((failures > 0)); then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "nr-agent checks passed"
