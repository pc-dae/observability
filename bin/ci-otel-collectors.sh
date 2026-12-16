#!/usr/bin/env bash

# Checks the otel-cluster and otel-node collector charts, for CI, see .github/workflows/ci.yaml:
# - renders each chart with New Relic, VictoriaMetrics, OpenShift and Kubernetes values, and validates each collector
#   config with otelcol-contrib validate, the collector version the charts deploy
# - checks the Prometheus label processors, transform/prometheus_job_names and transform/prometheus_metrics_path, are
#   only in the victoriametrics pipeline, which feeds VictoriaMetrics and Mimir, so New Relic's metrics don't change
# - runs those processors, as rendered, in otelcol-contrib on sample metrics and checks the job and metrics_path labels
#   they produce are the ones the kubernetes-mixin alert rules and dashboards select
# Needs helm, yq and curl, downloads otelcol-contrib unless OTELCOL is set to its path.
# Usage: bin/ci-otel-collectors.sh
# Version: 1.0

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'kill "${collector_pid:-}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# The collector version the charts deploy
version="$(yq '.imageVersion' "${ROOT}/otel/cluster/collector/values.yaml")"
if [[ "$(yq '.imageVersion' "${ROOT}/otel/node/collector/values.yaml")" != "${version}" ]]; then
    fail "otel-cluster and otel-node deploy different collector versions"
fi

function install_otelcol() {
    local arch tarball
    case "$(uname -m)" in
        x86_64) arch=amd64 ;;
        aarch64 | arm64) arch=arm64 ;;
        *) echo "unsupported architecture $(uname -m)" >&2; exit 1 ;;
    esac
    tarball="otelcol-contrib_${version}_linux_${arch}.tar.gz"
    local url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${version}"
    mkdir -p "${WORK}/otelcol"
    curl -sSfL -o "${WORK}/otelcol/${tarball}" "${url}/${tarball}"
    echo "$(curl -sSfL "${url}/${tarball}.sha256")  ${WORK}/otelcol/${tarball}" | sha256sum -c --quiet -
    tar -xzf "${WORK}/otelcol/${tarball}" -C "${WORK}/otelcol" otelcol-contrib
    OTELCOL="${WORK}/otelcol/otelcol-contrib"
}

if [[ -z "${OTELCOL:-}" ]]; then
    install_otelcol
fi
"${OTELCOL}" --version

# The environment variables the collectors' configs read, and the file otel-node's init container writes, for
# metricsgeneration/calculate_percentage
export K8S_POD_NAME=pod K8S_NODE_NAME=node K8S_NODE_IP=10.0.0.1 K8S_POD_IP=10.0.0.2 K8S_NAMESPACE=otel
# otel-node's hostmetrics root_path, the host's filesystem in the pod
mkdir -p "${WORK}/hostfs"
cat > "${WORK}/processor-config.yaml" <<'EOF'
rules:
  - name: node.cpu.usage.percentage
    type: scale
    metric1: node.container.cpu.usage.sum
    operation: divide
    scale_by: 4
EOF

for chart in otel/cluster/collector otel/node/collector; do
    helm dependency build "${ROOT}/${chart}" >/dev/null
done

# render <chart> <name> <helm args...>: writes the collector config to ${WORK}/<name>.yaml
function render() {
    local chart="$1" name="$2"
    shift 2
    helm template test "${ROOT}/${chart}" --set clusterName=ci "$@" > "${WORK}/${name}-manifests.yaml"
    yq 'select(.kind == "ConfigMap" and .data["collector.yaml"] != null) | .data["collector.yaml"]' \
        "${WORK}/${name}-manifests.yaml" |
        sed -e "s#\${file:/var/lib/otelcol/node-allocatable/processor-config.yaml}#\${file:${WORK}/processor-config.yaml}#" \
            -e "s#root_path: /hostfs\$#root_path: ${WORK}/hostfs#" > "${WORK}/${name}.yaml"
    if [[ ! -s "${WORK}/${name}.yaml" ]]; then
        fail "${name}: no collector config rendered"
        return
    fi
    if ! "${OTELCOL}" validate --config="${WORK}/${name}.yaml" >"${WORK}/${name}-validate.log" 2>&1; then
        cat "${WORK}/${name}-validate.log" >&2
        fail "${name}: otelcol-contrib validate"
    fi
}

# only_in_vm <config> <processor> <vm enabled>: the processor is used by the victoriametrics pipeline only, or not at all
function only_in_vm() {
    local config="$1" processor="$2" vm="$3" pipelines
    pipelines="$(P="${processor}" yq '.service.pipelines | to_entries | .[] | select(.value.processors[] == env(P)) | .key' \
        "${WORK}/${config}.yaml" | sort -u | tr '\n' ' ')"
    local want=""
    if [[ "${vm}" == "true" ]]; then want="metrics/victoriametrics "; fi
    if [[ "${pipelines}" != "${want}" ]]; then
        fail "${config}: ${processor} is in pipelines '${pipelines}', want '${want}'"
    fi
}

echo "Rendering and validating the collector configs"
common=(--set targets.splunk.enabled=false)
render otel/cluster/collector cluster-osc-nr "${common[@]}" --set clusterType=osc
render otel/cluster/collector cluster-osc-nr-vm "${common[@]}" --set clusterType=osc --set targets.victoriametrics.enabled=true
render otel/cluster/collector cluster-k8s-vm "${common[@]}" --set clusterType=k8s --set targets.newrelic.enabled=false \
    --set targets.victoriametrics.enabled=true --set platforms.kubernetes.controlPlaneComponents=true
render otel/cluster/collector cluster-k8s-nr-vm "${common[@]}" --set clusterType=k8s \
    --set targets.victoriametrics.enabled=true --set targets.victoriametrics.includeResourceMetrics=false \
    --set platforms.kubernetes.controlPlaneComponents=true
render otel/node/collector node-osc-nr "${common[@]}" --set clusterType=osc
render otel/node/collector node-osc-nr-vm "${common[@]}" --set clusterType=osc --set targets.victoriametrics.enabled=true
render otel/node/collector node-k8s-vm "${common[@]}" --set clusterType=k8s --set targets.newrelic.enabled=false \
    --set targets.victoriametrics.enabled=true
render otel/node/collector node-k8s-nr-vm "${common[@]}" --set clusterType=k8s \
    --set targets.victoriametrics.enabled=true --set targets.victoriametrics.includeResourceMetrics=false

echo "Checking the Prometheus label processors are in the victoriametrics pipeline only"
only_in_vm cluster-osc-nr transform/prometheus_job_names false
only_in_vm cluster-osc-nr-vm transform/prometheus_job_names true
only_in_vm cluster-k8s-vm transform/prometheus_job_names true
only_in_vm cluster-k8s-nr-vm transform/prometheus_job_names true
only_in_vm node-osc-nr transform/prometheus_metrics_path false
only_in_vm node-osc-nr-vm transform/prometheus_metrics_path true
only_in_vm node-k8s-vm transform/prometheus_metrics_path true
only_in_vm node-k8s-nr-vm transform/prometheus_metrics_path true

# The kubelet /metrics scrape, VictoriaMetrics and Mimir only, has metrics_path, the shared cAdvisor scrape doesn't
for config in node-osc-nr-vm node-k8s-nr-vm; do
    if [[ "$(yq '.receivers["prometheus/victoriametrics"].config.scrape_configs[] | select(.job_name == "kubelet") | .static_configs[0].labels.metrics_path' "${WORK}/${config}.yaml")" != "/metrics" ]]; then
        fail "${config}: the kubelet /metrics scrape has no metrics_path: /metrics label"
    fi
    if [[ "$(yq '.receivers["prometheus/cadvisor"].config.scrape_configs[0].static_configs[0].labels.metrics_path' "${WORK}/${config}.yaml")" != "null" ]]; then
        fail "${config}: the cAdvisor scrape, shared with New Relic, has a metrics_path label"
    fi
done

# A gauge datapoint, with the given datapoint attributes, from a resource with the given service.name
function resource_metrics() {
    local service="$1" attributes="$2"
    cat <<EOF
{"resource": {"attributes": [{"key": "service.name", "value": {"stringValue": "${service}"}}]},
 "scopeMetrics": [{"metrics": [{"name": "up", "gauge": {"dataPoints": [
   {"timeUnixNano": "1700000000000000000", "asDouble": 1, "attributes": ${attributes}}]}}]}]}
EOF
}

# run_processor <config> <processor> <input>: runs the rendered processor on the OTLP JSON input, writes the output
# to ${WORK}/<processor's name>.out.json
function run_processor() {
    local config="$1" processor="$2" input="$3" name="${2#transform/}"
    local dir="${WORK}/${name}"
    mkdir -p "${dir}"
    cp "${input}" "${dir}/input.json"
    P="${processor}" yq '.processors[env(P)]' "${WORK}/${config}.yaml" > "${dir}/processor.yaml"
    cat > "${dir}/config.yaml" <<EOF
receivers:
  otlpjsonfile:
    include: [${dir}/input.json]
    start_at: beginning
processors:
  ${processor}: \${file:${dir}/processor.yaml}
exporters:
  file:
    path: ${dir}/output.json
service:
  telemetry:
    metrics:
      level: none
  pipelines:
    metrics:
      receivers: [otlpjsonfile]
      processors: [${processor}]
      exporters: [file]
EOF
    "${OTELCOL}" --config="${dir}/config.yaml" >"${dir}/collector.log" 2>&1 &
    collector_pid=$!
    for _ in $(seq 1 60); do
        if [[ -s "${dir}/output.json" ]]; then break; fi
        sleep 0.5
    done
    sleep 1
    kill "${collector_pid}" 2>/dev/null || true
    wait "${collector_pid}" 2>/dev/null || true
    collector_pid=""
    if [[ ! -s "${dir}/output.json" ]]; then
        cat "${dir}/collector.log" >&2
        fail "${processor}: no output from the collector"
        return 1
    fi
    cp "${dir}/output.json" "${WORK}/${name}.out.json"
}

echo "Running transform/prometheus_job_names on sample control plane metrics"
{
    echo '{"resourceMetrics": ['
    resource_metrics kubernetes-apiserver '[]'
    echo ','
    resource_metrics controller-manager '[]'
    echo ','
    resource_metrics scheduler '[]'
    echo ','
    resource_metrics kube-state-metrics '[]'
    echo ']}'
} | jq -c . > "${WORK}/job-names-input.json"
if run_processor cluster-k8s-vm transform/prometheus_job_names "${WORK}/job-names-input.json"; then
    got="$(jq -r '.resourceMetrics[].resource.attributes[] | select(.key == "service.name") | .value.stringValue' \
        "${WORK}/prometheus_job_names.out.json" | sort | tr '\n' ' ')"
    want="apiserver kube-controller-manager kube-scheduler kube-state-metrics "
    if [[ "${got}" != "${want}" ]]; then
        fail "transform/prometheus_job_names: got service.names '${got}', want '${want}'"
    fi
fi

echo "Running transform/prometheus_metrics_path on sample kubelet and node-exporter metrics"
{
    echo '{"resourceMetrics": ['
    resource_metrics kubelet '[{"key": "node", "value": {"stringValue": "cadvisor"}}]'
    echo ','
    resource_metrics kubelet '[{"key": "node", "value": {"stringValue": "kubelet"}}, {"key": "metrics_path", "value": {"stringValue": "/metrics"}}]'
    echo ','
    resource_metrics node-exporter '[{"key": "node", "value": {"stringValue": "node-exporter"}}]'
    echo ']}'
} | jq -c . > "${WORK}/metrics-path-input.json"
if run_processor node-k8s-vm transform/prometheus_metrics_path "${WORK}/metrics-path-input.json"; then
    got="$(jq -r '.resourceMetrics[].scopeMetrics[].metrics[].gauge.dataPoints[] |
        [(.attributes[] | select(.key == "node") | .value.stringValue),
         ((.attributes[] | select(.key == "metrics_path") | .value.stringValue) // "none")] | join("=")' \
        "${WORK}/prometheus_metrics_path.out.json" | sort | tr '\n' ' ')"
    want="cadvisor=/metrics/cadvisor kubelet=/metrics node-exporter=none "
    if [[ "${got}" != "${want}" ]]; then
        fail "transform/prometheus_metrics_path: got '${got}', want '${want}'"
    fi
fi

if ((failures > 0)); then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "All otel collector checks passed"
