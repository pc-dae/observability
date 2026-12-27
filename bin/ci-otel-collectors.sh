#!/usr/bin/env bash

# Checks the otel-cluster, otel-node, otel-gateway, otel-forwarder and host-config collector charts, for CI, see
# .github/workflows/ci.yaml:
# - renders each chart with New Relic, VictoriaMetrics, OpenShift and Kubernetes values, and validates each collector
#   config with otelcol-contrib validate, the collector version the charts deploy
# - checks the Prometheus label processors, transform/prometheus_job_names and transform/prometheus_metrics_path, are
#   only in the victoriametrics pipeline, which feeds VictoriaMetrics and Mimir, so New Relic's metrics don't change
# - runs those processors, as rendered, in otelcol-contrib on sample metrics and checks the job and metrics_path labels
#   they produce are the ones the kubernetes-mixin alert rules and dashboards select
# - checks otel-cluster's podAnnotationScrape: off by default with an unchanged config, required namespaces, and its
#   kubernetes-pods job's relabelling, run in otelcol-contrib on targets with the labels Kubernetes discovery gives
#   annotated pods, scraping a local server
# - checks the memory_limiter and GOMEMLIMIT values of otel-gateway, otel-cluster and otel-node: their defaults,
#   set values and invalid values
# - runs otel-gateway's refusal restart liveness probe, as rendered, against a local server with sample collector
#   metrics, and checks it fails only when the receivers have refused more than refusalRestart.maxRefusedPercent of
#   what they received over refusalRestart.minutes, or the health check fails
# - checks otel-gateway's pprof extension is off by default, and validates the config with it on
# - runs the copy-utilities init container command of otel-gateway, otel-cluster, otel-node and otel-forwarder, as
#   rendered, twice on the same directory, as the kubelet does after a node restart, and checks both runs succeed
# - checks otel-gateway's targets.newrelic.lowDataMode: off by default with an unchanged config, its processors only in
#   the New Relic pipelines, including the New Relic logs pipeline when targets.newrelic.logs is on, an invalid
#   minSeverity fails, and runs its filters in otelcol-contrib on sample metrics and logs, checking which are sent to
#   New Relic
# - checks otel-gateway's recreate-statefulset hook, a pre-upgrade and pre-rollback Job: its expected
#   volumeClaimTemplates match the StatefulSet's, with VictoriaMetrics, with Mimir and with both, and runs its script,
#   as rendered, with a kubectl stub, checking it deletes the StatefulSet and its pods, --cascade=foreground, only when the live
#   StatefulSet's volumeClaimTemplates differ
# - checks otel-forwarder's recreate-statefulset hook in the same way, with and without the VictoriaMetrics and Loki
#   targets
# - checks targets.newrelic.logs, the logs to New Relic: off by default, the otel-node, otel-gateway, otel-forwarder and
#   host-config configs validate with it on, in direct and forward mode, the log pipelines send to New Relic's own
#   exporter, and runs the gateway's resource/newrelic_logs processor and otlp_http/newrelic_container_logs exporter, as
#   rendered, on a sample container log, sending to a local server, checking the path, api-key and attributes
# - checks otel-gateway's traces, targets.tempo and targets.newrelic.traces: off by default with no receiver, pipelines
#   or ports, each target's pipeline, exporter, ports, auth and TLS, New Relic's sampler only in its pipeline, forward
#   mode and invalid sampling percentages are refused, and sends a sample trace to the rendered otlp/traces receiver,
#   through its resource/cluster and batch/traces processors and otlp_http/tempo exporter, to a local server, checking
#   the path and attributes
# Needs helm, yq, jq, python3 and curl, downloads otelcol-contrib unless OTELCOL is set to its path.
# Usage: bin/ci-otel-collectors.sh
# Version: 1.10

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'kill "${collector_pid:-}" "${server_pid:-}" 2>/dev/null || true; rm -rf "${WORK}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# The collector version the charts deploy
version="$(yq '.imageVersion' "${ROOT}/otel/cluster/collector/values.yaml")"
for chart in node gateway; do
    if [[ "$(yq '.imageVersion' "${ROOT}/otel/${chart}/collector/values.yaml")" != "${version}" ]]; then
        fail "otel-cluster and otel-${chart} deploy different collector versions"
    fi
done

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
export K8S_POD_NAME=pod K8S_POD_UID=uid K8S_NODE_NAME=node K8S_NODE_IP=10.0.0.1 K8S_POD_IP=10.0.0.2 K8S_NAMESPACE=otel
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

for chart in otel/cluster/collector otel/node/collector otel/gateway/collector otel/forwarder/collector otel/host/config; do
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

# run_processor <config> <processor> <input> [<signal>]: runs the rendered processor on the OTLP JSON input, metrics
# unless signal is logs, writes the output to ${WORK}/<processor's name, without its type>.out.json
function run_processor() {
    local config="$1" processor="$2" input="$3" signal="${4:-metrics}" name="${2#*/}"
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
    ${signal}:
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

echo "Checking otel-cluster's podAnnotationScrape"
# Off, the default, the config is the same as without the values
render otel/cluster/collector cluster-k8s-vm-pods-off "${common[@]}" --set clusterType=k8s \
    --set targets.newrelic.enabled=false --set targets.victoriametrics.enabled=true \
    --set platforms.kubernetes.controlPlaneComponents=true --set podAnnotationScrape.enabled=false \
    --set 'podAnnotationScrape.namespaces={voters}'
if ! diff -u "${WORK}/cluster-k8s-vm.yaml" "${WORK}/cluster-k8s-vm-pods-off.yaml" >&2; then
    fail "podAnnotationScrape.enabled=false changes the otel-cluster config"
fi
# On, with VictoriaMetrics disabled, there's nothing to send the metrics to, so no job
render otel/cluster/collector cluster-osc-nr-pods "${common[@]}" --set clusterType=osc \
    --set podAnnotationScrape.enabled=true --set 'podAnnotationScrape.namespaces={voters}'
if [[ "$(yq '.receivers["prometheus/victoriametrics"]' "${WORK}/cluster-osc-nr-pods.yaml")" != "null" ]]; then
    fail "cluster-osc-nr-pods: prometheus/victoriametrics is configured without targets.victoriametrics"
fi
# On, with only the kubernetes-pods job, prometheus/victoriametrics is still turned on and in the pipeline
render otel/cluster/collector cluster-k8s-vm-pods "${common[@]}" --set clusterType=k8s \
    --set targets.newrelic.enabled=false --set targets.victoriametrics.enabled=true \
    --set backends.victoria-metrics.enabled=false --set backends.victoria-metrics-operator.enabled=false \
    --set backends.loki.enabled=false --set platforms.kubernetes.coreDNS.enabled=false \
    --set podAnnotationScrape.enabled=true --set 'podAnnotationScrape.namespaces={voters,other}' \
    --set podAnnotationScrape.interval=15s
config="${WORK}/cluster-k8s-vm-pods.yaml"
got="$(yq -o=json '.receivers["prometheus/victoriametrics"].config.scrape_configs[] |
    select(.job_name == "kubernetes-pods") | [.scrape_interval, .kubernetes_sd_configs[0].role,
    (.kubernetes_sd_configs[0].namespaces.names | join(","))] | join(" ")' "${config}" | jq -r .)"
if [[ "${got}" != "15s pod voters,other" ]]; then
    fail "cluster-k8s-vm-pods: kubernetes-pods job is '${got}', want '15s pod voters,other'"
fi
if [[ "$(yq '.service.pipelines["metrics/victoriametrics"].receivers[] | select(. == "prometheus/victoriametrics")' "${config}")" != "prometheus/victoriametrics" ]]; then
    fail "cluster-k8s-vm-pods: prometheus/victoriametrics isn't in the metrics/victoriametrics pipeline"
fi
# On, without namespaces, fails
if helm template test "${ROOT}/otel/cluster/collector" --set clusterName=ci "${common[@]}" --set clusterType=k8s \
    --set targets.victoriametrics.enabled=true --set podAnnotationScrape.enabled=true >/dev/null 2>&1; then
    fail "podAnnotationScrape.enabled=true without namespaces renders, want an error"
fi

echo "Running the kubernetes-pods job's relabelling on annotated pods' targets"
pods="${WORK}/pods"
mkdir -p "${pods}"
# A server that serves metrics on every path and logs each request's port and path
cat > "${pods}/server.py" <<'EOF_PY'
import http.server, sys, threading
log = open(sys.argv[1], "a", buffering=1)
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        log.write("%d %s\n" % (self.server.server_port, self.path))
        body = b"# TYPE sample_total counter\nsample_total 1\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
servers = [http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) for _ in range(2)]
print(" ".join(str(s.server_port) for s in servers), flush=True)
for s in servers[1:]:
    threading.Thread(target=s.serve_forever, daemon=True).start()
servers[0].serve_forever()
EOF_PY
python3 -I "${pods}/server.py" "${pods}/requests.log" > "${pods}/ports" &
server_pid=$!
for _ in $(seq 1 20); do
    if [[ -s "${pods}/ports" ]]; then break; fi
    sleep 0.25
done
read -r metrics_port other_port < "${pods}/ports"
# pod_target <pod> <container port> <phase> <scrape annotation> <path annotation>: a target as Kubernetes discovery
# gives one, for a container port of a pod in the voters namespace, annotated with port ${metrics_port}
function pod_target() {
    local labels
    labels="$(jq -nc --arg pod "$1" --arg phase "$3" --arg scrape "$4" --arg path "$5" --arg port "${metrics_port}" '{
        __meta_kubernetes_namespace: "voters", __meta_kubernetes_pod_name: $pod, __meta_kubernetes_pod_ip: "127.0.0.1",
        __meta_kubernetes_pod_phase: $phase, __meta_kubernetes_pod_label_app: $pod,
        __meta_kubernetes_pod_annotation_prometheus_io_port: $port}
        + (if $scrape == "" then {} else {__meta_kubernetes_pod_annotation_prometheus_io_scrape: $scrape} end)
        + (if $path == "" then {} else {__meta_kubernetes_pod_annotation_prometheus_io_path: $path} end)')"
    jq -nc --arg target "127.0.0.1:$2" --argjson labels "${labels}" '{targets: [$target], labels: $labels}'
}
# voters-api: two container ports, one target after relabelling, at its annotated path. sim-worker: the default
# /metrics. Not scraped: a pod without the annotation, one annotated "false" and one that has Succeeded
jq -s . > "${pods}/static.json" <<EOF_TARGETS
$(pod_target voters-api "${other_port}" Running true /actuator/prometheus)
$(pod_target voters-api "${metrics_port}" Running true /actuator/prometheus)
$(pod_target sim-worker "${metrics_port}" Running true "")
$(pod_target unannotated "${metrics_port}" Running "" /unannotated)
$(pod_target opted-out "${metrics_port}" Running false /opted-out)
$(pod_target completed "${metrics_port}" Succeeded true /completed)
EOF_TARGETS
STATIC="${pods}/static.json" yq '.receivers["prometheus/victoriametrics"].config.scrape_configs[] |
    select(.job_name == "kubernetes-pods") | .scrape_interval = "1s" | del(.kubernetes_sd_configs) |
    .static_configs = load(env(STATIC))' "${config}" > "${pods}/job.yaml"
cat > "${pods}/config.yaml" <<EOF_CONFIG
receivers:
  prometheus:
    config:
      scrape_configs:
        - \${file:${pods}/job.yaml}
exporters:
  file:
    path: ${pods}/output.json
service:
  telemetry:
    metrics:
      level: none
  pipelines:
    metrics:
      receivers: [prometheus]
      exporters: [file]
EOF_CONFIG
"${OTELCOL}" --config="${pods}/config.yaml" >"${pods}/collector.log" 2>&1 &
collector_pid=$!
# Until sim-worker, one target, has been scraped 5 times
for _ in $(seq 1 60); do
    if (($(grep -c ' /metrics$' "${pods}/requests.log" 2>/dev/null || true) >= 5)); then break; fi
    sleep 0.5
done
kill "${collector_pid}" 2>/dev/null || true
wait "${collector_pid}" 2>/dev/null || true
collector_pid=""
kill "${server_pid}" 2>/dev/null || true
wait "${server_pid}" 2>/dev/null || true
if [[ ! -s "${pods}/output.json" ]]; then
    cat "${pods}/collector.log" >&2
    fail "kubernetes-pods: no output from the collector"
else
    got="$(sort -u "${pods}/requests.log" | tr '\n' ' ')"
    want="${metrics_port} /actuator/prometheus ${metrics_port} /metrics "
    if [[ "${got}" != "${want}" ]]; then
        fail "kubernetes-pods: scraped '${got}', want '${want}'"
    fi
    # One target per pod, not one per container port: voters-api's two container port targets would be scraped twice
    # as often as sim-worker's one
    scrapes="$(grep -c ' /actuator/prometheus$' "${pods}/requests.log" || true)"
    single="$(grep -c ' /metrics$' "${pods}/requests.log" || true)"
    if ((single < 5 || scrapes > single + 1)); then
        fail "kubernetes-pods: voters-api, two container ports, scraped ${scrapes} times, sim-worker, one, ${single} times, want one target per pod scraped at least 5 times"
    fi
    got="$(jq -r '.resourceMetrics[] | .resource.attributes as $r | .scopeMetrics[].metrics[] |
        select(.name == "sample_total") | .sum.dataPoints[] | [
        ($r[] | select(.key == "service.name") | .value.stringValue),
        ((.attributes[] | select(.key == "namespace") | .value.stringValue) // "none"),
        ((.attributes[] | select(.key == "pod") | .value.stringValue) // "none"),
        ((.attributes[] | select(.key == "app") | .value.stringValue) // "none")] | join("/")' \
        "${pods}/output.json" | sort -u | tr '\n' ' ')"
    want="kubernetes-pods/voters/sim-worker/sim-worker kubernetes-pods/voters/voters-api/voters-api "
    if [[ "${got}" != "${want}" ]]; then
        fail "kubernetes-pods: got series job/namespace/pod/app '${got}', want '${want}'"
    fi
fi

echo "Checking the memory_limiter, GOMEMLIMIT and the gateway's refusal restart"
helm dependency build "${ROOT}/otel/gateway/collector" >/dev/null
gateway=(--set clusterType=k8s --set targets.splunk.enabled=false --set targets.newrelic.enabled=false
    --set targets.victoriametrics.enabled=true)
# manifests <chart> <name> <helm args...>: writes the chart's manifests to ${WORK}/<name>-manifests.yaml, and its
# collector config to ${WORK}/<name>.yaml
function manifests() {
    local chart="$1" name="$2"
    shift 2
    helm template test "${ROOT}/${chart}" --set clusterName=ci "$@" > "${WORK}/${name}-manifests.yaml"
    yq 'select(.kind == "ConfigMap" and .data["collector.yaml"] != null) | .data["collector.yaml"]' \
        "${WORK}/${name}-manifests.yaml" > "${WORK}/${name}.yaml"
}
# check_limits <name> <limiter> <gomemlimit>: the rendered memory_limiter, "check_interval limit spike", and the
# collector container's GOMEMLIMIT, "none" when it isn't set
function check_limits() {
    local name="$1" got
    got="$(yq '.processors.memory_limiter | [.check_interval, .limit_percentage, .spike_limit_percentage] | join(" ")' \
        "${WORK}/${name}.yaml")"
    if [[ "${got}" != "$2" ]]; then
        fail "${name}: memory_limiter is '${got}', want '$2'"
    fi
    got="$(yq ea '[select(.kind == "StatefulSet" or .kind == "DaemonSet") | .spec.template.spec.containers[] |
        select(.name == "otc-container") | .env[] | select(.name == "GOMEMLIMIT") | .value] | .[0] // "none"' \
        "${WORK}/${name}-manifests.yaml")"
    if [[ "${got}" != "$3" ]]; then
        fail "${name}: GOMEMLIMIT is '${got}', want '$3'"
    fi
}
limits=(--set resources.limits.memory=1536Mi --set memoryLimiter.limitPercentage=85
    --set memoryLimiter.spikeLimitPercentage=10 --set memoryLimiter.checkInterval=2s --set goMemLimitPercentage=70)
for chart in gateway cluster node; do
    if [[ "${chart}" == gateway ]]; then args=("${gateway[@]}"); else args=("${common[@]}" --set clusterType=k8s \
        --set targets.newrelic.enabled=false --set targets.victoriametrics.enabled=true); fi
    # The defaults are the values before they were configurable: 75 and 15, GOMEMLIMIT 80% of the memory limit
    manifests "otel/${chart}/collector" "${chart}-limits-default" "${args[@]}" --set resources.limits.memory=1536Mi
    check_limits "${chart}-limits-default" "1s 75 15" "1228MiB"
    manifests "otel/${chart}/collector" "${chart}-limits" "${args[@]}" "${limits[@]}"
    check_limits "${chart}-limits" "2s 85 10" "1075MiB"
    manifests "otel/${chart}/collector" "${chart}-limits-nogomem" "${args[@]}" "${limits[@]}" --set goMemLimitPercentage=0
    check_limits "${chart}-limits-nogomem" "2s 85 10" "none"
    # Every pipeline still starts with the memory_limiter
    got="$(yq '[.service.pipelines[] | select(.processors[0] != "memory_limiter")] | length' "${WORK}/${chart}-limits.yaml")"
    if [[ "${got}" != "0" ]]; then
        fail "${chart}-limits: ${got} pipeline(s) don't start with memory_limiter"
    fi
    for bad in "memoryLimiter.limitPercentage=101" "memoryLimiter.spikeLimitPercentage=75" \
        "memoryLimiter.spikeLimitPercentage=-1" "goMemLimitPercentage=101"; do
        if helm template test "${ROOT}/otel/${chart}/collector" --set clusterName=ci "${args[@]}" --set "${bad}" \
            >/dev/null 2>&1; then
            fail "${chart}: ${bad} renders, want an error"
        fi
    done
done
if ! "${OTELCOL}" validate --config="${WORK}/cluster-limits.yaml" >"${WORK}/cluster-limits-validate.log" 2>&1; then
    cat "${WORK}/cluster-limits-validate.log" >&2
    fail "cluster-limits: otelcol-contrib validate"
fi

# The gateway's liveness probe: the health check when refusalRestart is off, the refusal check when it's on
manifests otel/gateway/collector gateway-refusal-off "${gateway[@]}" --set refusalRestart.enabled=false
if [[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "otc-container") |
    .livenessProbe.httpGet.port' "${WORK}/gateway-refusal-off-manifests.yaml")" != "13133" ]]; then
    fail "gateway-refusal-off: the liveness probe isn't the health check"
fi
if helm template test "${ROOT}/otel/gateway/collector" --set clusterName=ci "${gateway[@]}" \
    --set refusalRestart.minutes=0 >/dev/null 2>&1; then
    fail "gateway: refusalRestart.minutes=0 renders, want an error"
fi
for bad in 100 -1; do
    if helm template test "${ROOT}/otel/gateway/collector" --set clusterName=ci "${gateway[@]}" \
        --set "refusalRestart.maxRefusedPercent=${bad}" >/dev/null 2>&1; then
        fail "gateway: refusalRestart.maxRefusedPercent=${bad} renders, want an error"
    fi
done
manifests otel/gateway/collector gateway-refusal-default "${gateway[@]}"
if ! grep -q '^ *MAX_REFUSED_PERCENT=50$' "${WORK}/gateway-refusal-default-manifests.yaml"; then
    fail "gateway-refusal-default: the liveness probe has no MAX_REFUSED_PERCENT=50, the default"
fi
manifests otel/gateway/collector gateway-refusal "${gateway[@]}" --set refusalRestart.minutes=5 \
    --set refusalRestart.maxRefusedPercent=60
probe="${WORK}/probe"
mkdir -p "${probe}"
yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[] | select(.name == "otc-container") |
    .livenessProbe.exec.command[2]' "${WORK}/gateway-refusal-manifests.yaml" > "${probe}/probe.sh"
if ! grep -q '^LIMIT_SECONDS=300$' "${probe}/probe.sh"; then
    fail "gateway-refusal: the liveness probe has no LIMIT_SECONDS=300, for refusalRestart.minutes=5"
fi
if ! grep -q '^MAX_REFUSED_PERCENT=60$' "${probe}/probe.sh"; then
    fail "gateway-refusal: the liveness probe has no MAX_REFUSED_PERCENT=60, for refusalRestart.maxRefusedPercent=60"
fi
# A server for the probe: the health check on one port, the collector's metrics, from ${probe}/metrics, on the other.
# ${probe}/health holds the health check's status code
cat > "${probe}/server.py" <<'EOF_PY'
import http.server, os, sys, threading
directory = sys.argv[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.server.server_port == servers[0].server_port:
            status, body = int(open(os.path.join(directory, "health")).read()), b"{}"
        else:
            status, body = 200, open(os.path.join(directory, "metrics"), "rb").read()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
servers = [http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) for _ in range(2)]
print(" ".join(str(s.server_port) for s in servers), flush=True)
threading.Thread(target=servers[1].serve_forever, daemon=True).start()
servers[0].serve_forever()
EOF_PY
echo 200 > "${probe}/health"
: > "${probe}/metrics"
python3 -I "${probe}/server.py" "${probe}" > "${probe}/ports" &
server_pid=$!
for _ in $(seq 1 20); do
    if [[ -s "${probe}/ports" ]]; then break; fi
    sleep 0.25
done
read -r health_port metrics_port < "${probe}/ports"
# The utilities the probe runs from /utils, busybox's in the pod, the runner's or busybox's here
mkdir -p "${probe}/utils"
for tool in sh wget awk; do
    if command -v busybox >/dev/null; then
        printf '#!/bin/sh\nexec busybox %s "$@"\n' "${tool}" > "${probe}/utils/${tool}"
        chmod +x "${probe}/utils/${tool}"
    else
        ln -sf "$(command -v "${tool}")" "${probe}/utils/${tool}"
    fi
done
sed -e "s#/utils/#${probe}/utils/#g" -e "s#127.0.0.1:13133#127.0.0.1:${health_port}#" \
    -e "s#127.0.0.1:8888#127.0.0.1:${metrics_port}#" "${probe}/probe.sh" > "${probe}/run.sh"
# metrics <accepted> <refused>: the collector's receiver counters, split over receivers and signals
function metrics() {
    cat > "${probe}/metrics" <<EOF_METRICS
# TYPE otelcol_receiver_accepted_metric_points_total counter
otelcol_receiver_accepted_metric_points_total{receiver="otlp/victoriametrics",transport="http"} $(($1 - 1))
otelcol_receiver_accepted_log_records_total{receiver="otlp/node_logs",transport="http"} 1
otelcol_receiver_refused_metric_points_total{receiver="otlp/victoriametrics",transport="http"} $(($2 / 2))
otelcol_receiver_refused_log_records_total{receiver="otlp/node_logs",transport="http"} $(($2 - $2 / 2))
otelcol_exporter_queue_size{exporter="otlp_http/loki"} 99
EOF_METRICS
}
# step <description> <want exit code>: runs the probe
function step() {
    local code=0
    sh "${probe}/run.sh" >"${probe}/out" 2>&1 || code=$?
    if [[ "${code}" != "$2" ]]; then
        cat "${probe}/out" >&2
        fail "liveness probe, $1: exit ${code}, want $2"
    fi
}
state="${probe}/utils/refusal-window"
# age_state <seconds>: makes the window's samples that much older
function age_state() {
    awk -v by="$1" '{ print $1 - by, $2, $3 }' "${state}" > "${state}.new"
    mv "${state}.new" "${state}"
}
# window <accepted> <refused> <description> <want exit code>: starts a window with a sample of those counters, ages it
# by refusalRestart.minutes, and runs the probe on the metrics already set
function window() {
    local want_metrics
    want_metrics="$(cat "${probe}/metrics")"
    rm -f "${state}"
    metrics "$1" "$2"; step "$3, first sample" 0
    age_state 300
    printf '%s\n' "${want_metrics}" > "${probe}/metrics"
    step "$3" "$4"
}
metrics 10 0; step "first run" 0
metrics 10 0; step "nothing received" 0
metrics 10 6; step "refusing, under 300s" 0
age_state 200
metrics 10 9; step "refusing for 200s, under 300s" 0
age_state 100
metrics 10 12; step "refused and accepted none for 300s" 1
metrics 10 16; step "still refusing" 1
metrics 200 0; window 100 0 "accepting, refusing none" 0
metrics 100 10; window 100 10 "nothing received for 300s" 0
metrics 140 70; window 100 10 "refused 60 of 100, not more than 60%" 0
metrics 139 71; window 100 10 "refused 61 of 100, more than 60%" 1
metrics 190 40; window 100 10 "refused 30 of 120, 25%" 0
metrics 101 40; window 100 10 "refused 30 and accepted 1" 1
# The window's base is the newest sample at least 300s old, and the samples before it are dropped
rm -f "${state}"
metrics 100 0; step "base, first sample" 0
age_state 100
metrics 200 0; step "base, second sample" 0
age_state 250
metrics 210 50; step "refused 50 of 110 since the sample 350s ago" 0
if [[ "$(wc -l < "${state}")" != "3" ]]; then
    cat "${state}" >&2
    fail "liveness probe: the window has $(wc -l < "${state}") samples, want 3"
fi
age_state 60
metrics 210 120; step "refused 120 of 130 since the sample 410s ago" 1
if [[ "$(head -n 1 "${state}" | awk '{ print $2, $3 }')" != "200 0" ]]; then
    cat "${state}" >&2
    fail "liveness probe: the window's base isn't the newest sample 300s old or more"
fi
metrics 2 1; step "counters reset by a restart" 0
if [[ "$(wc -l < "${state}")" != "1" ]]; then
    fail "liveness probe: a counter reset didn't start a new window"
fi
age_state 300
: > "${probe}/metrics"; step "no receiver metrics" 0
if [[ "$(awk '{ print $2, $3 }' "${state}")" != "2 1" ]]; then
    fail "liveness probe: no receiver metrics changed the window"
fi
echo 500 > "${probe}/health"
metrics 3 1; step "health check failing" 1
echo 200 > "${probe}/health"
kill "${server_pid}" 2>/dev/null || true
wait "${server_pid}" 2>/dev/null || true
server_pid=""
rm -f "${state}"
step "health check down" 1

# The gateway's pprof extension: off by default, on localhost when enabled, and a valid config
if [[ "$(yq '.extensions | has("pprof")' "${WORK}/gateway-refusal-default.yaml")" != "false" ]] ||
    [[ "$(yq '.service.extensions | contains(["pprof"])' "${WORK}/gateway-refusal-default.yaml")" != "false" ]]; then
    fail "gateway: the pprof extension is on by default"
fi
manifests otel/gateway/collector gateway-pprof "${gateway[@]}" --set pprof.enabled=true
if [[ "$(yq '.extensions.pprof.endpoint + " " + (.service.extensions | contains(["pprof"]) | tostring)' \
    "${WORK}/gateway-pprof.yaml")" != "localhost:1777 true" ]]; then
    fail "gateway-pprof: pprof isn't on localhost:1777 and in the service's extensions"
fi
if ! "${OTELCOL}" validate --config="${WORK}/gateway-pprof.yaml" >"${WORK}/gateway-pprof-validate.log" 2>&1; then
    cat "${WORK}/gateway-pprof-validate.log" >&2
    fail "gateway-pprof: otelcol-contrib validate"
fi

# The copy-utilities init container must be idempotent: when the kubelet recreates a pod's sandbox, e.g. after a node
# restart, it runs the init containers again with the same emptyDir, and a command that fails on the files the first
# run left, e.g. ln -s, leaves the collector in Init:CrashLoopBackOff until the pod is deleted
echo "Running each collector's copy-utilities init container command twice"
helm dependency build "${ROOT}/otel/forwarder/collector" >/dev/null
# copy_utilities <chart> <name> <helm args...>: runs the rendered command twice on the same directory, with /bin/busybox
# and /utils mapped into ${WORK}, and checks both runs succeed and leave busybox and its links
function copy_utilities() {
    local chart="$1" name="$2" command dir run
    shift 2
    command="$(helm template test "${ROOT}/${chart}" --set clusterName=ci "$@" |
        yq 'select(.kind == "StatefulSet" or .kind == "DaemonSet") | .spec.template.spec.initContainers[] |
            select(.name == "copy-utilities") | .command[2]')"
    if [[ -z "${command}" ]]; then
        fail "${name}: no copy-utilities init container rendered"
        return
    fi
    dir="${WORK}/copy-utilities/${name}"
    mkdir -p "${dir}/bin" "${dir}/utils"
    echo "busybox" > "${dir}/bin/busybox"
    command="${command//\/bin\/busybox/${dir}/bin/busybox}"
    command="${command//\/utils/${dir}/utils}"
    for run in 1 2; do
        if ! sh -c "${command}" >"${dir}/run-${run}.log" 2>&1; then
            cat "${dir}/run-${run}.log" >&2
            fail "${name}: copy-utilities failed on run ${run}"
            return
        fi
    done
    if ! cmp -s "${dir}/bin/busybox" "${dir}/utils/busybox"; then
        fail "${name}: copy-utilities didn't copy busybox"
    fi
    for tool in sh wget grep awk; do
        if [[ "$(readlink "${dir}/utils/${tool}")" != "${dir}/utils/busybox" ]]; then
            fail "${name}: copy-utilities didn't link ${tool} to busybox"
        fi
    done
}
copy_utilities otel/gateway/collector gateway "${gateway[@]}"
copy_utilities otel/cluster/collector cluster "${common[@]}" --set clusterType=k8s
copy_utilities otel/node/collector node "${common[@]}" --set clusterType=k8s
copy_utilities otel/forwarder/collector forwarder "${common[@]}" --set mceDnsSuffix=example.com

echo "Checking otel-gateway's targets.newrelic.lowDataMode"
render otel/gateway/collector gateway-nr "${common[@]}"
render otel/gateway/collector gateway-nr-ldm-off "${common[@]}" --set targets.newrelic.lowDataMode.enabled=false
if ! diff -u "${WORK}/gateway-nr.yaml" "${WORK}/gateway-nr-ldm-off.yaml" >&2; then
    fail "targets.newrelic.lowDataMode.enabled=false changes the otel-gateway config"
fi
if grep -q 'newrelic_low_data' "${WORK}/gateway-nr.yaml"; then
    fail "gateway-nr: low data mode processors are configured with lowDataMode off, the default"
fi
render otel/gateway/collector gateway-nr-vm-loki-ldm "${common[@]}" --set targets.victoriametrics.enabled=true \
    --set targets.loki.enabled=true --set targets.newrelic.lowDataMode.enabled=true
render otel/gateway/collector gateway-forward-ldm "${common[@]}" --set mode=forward --set mceDnsSuffix=ci.local \
    --set targets.newrelic.lowDataMode.enabled=true
render otel/gateway/collector gateway-vm-ldm "${common[@]}" --set targets.newrelic.enabled=false \
    --set targets.victoriametrics.enabled=true --set targets.newrelic.lowDataMode.enabled=true
if grep -q 'newrelic_low_data' "${WORK}/gateway-vm-ldm.yaml"; then
    fail "gateway-vm-ldm: low data mode processors are configured without targets.newrelic"
fi
# pipelines_with <config> <processor>: the pipelines the processor is in
function pipelines_with() {
    P="$2" yq '.service.pipelines | to_entries | .[] | select(.value.processors[] == env(P)) | .key' \
        "${WORK}/$1.yaml" | sort -u | tr '\n' ' '
}
for config in gateway-nr-vm-loki-ldm gateway-forward-ldm; do
    for want in "filter/newrelic_low_data_metrics=metrics/nr " "interval/newrelic_low_data=metrics/nr " \
        "filter/newrelic_low_data_logs=logs/k8s_events_newrelic "; do
        processor="${want%%=*}"
        got="$(pipelines_with "${config}" "${processor}")"
        if [[ "${got}" != "${want#*=}" ]]; then
            fail "${config}: ${processor} is in pipelines '${got}', want '${want#*=}'"
        fi
    done
    # The interval processor is last but the batch processor, after the New Relic attribute processors
    got="$(yq '.service.pipelines["metrics/nr"].processors | .[length - 2]' "${WORK}/${config}.yaml")"
    if [[ "${got}" != "interval/newrelic_low_data" ]]; then
        fail "${config}: metrics/nr's last processor but one is '${got}', want interval/newrelic_low_data"
    fi
done
# With targets.newrelic.logs on, the logs filter is also in the New Relic logs pipeline, before its other processors
for mode in direct forward; do
    config="gateway-${mode}-ldm-nrlogs"
    render otel/gateway/collector "${config}" "${common[@]}" --set mode="${mode}" --set mceDnsSuffix=ci.local \
        --set targets.newrelic.lowDataMode.enabled=true --set targets.newrelic.logs.enabled=true
    want="logs/k8s_events_newrelic logs/newrelic_logs "
    got="$(pipelines_with "${config}" filter/newrelic_low_data_logs)"
    if [[ "${got}" != "${want}" ]]; then
        fail "${config}: filter/newrelic_low_data_logs is in pipelines '${got}', want '${want}'"
    fi
    got="$(yq '.service.pipelines["logs/newrelic_logs"].processors | join(" ")' "${WORK}/${config}.yaml")"
    want="memory_limiter filter/newrelic_low_data_logs resource/newrelic_logs resource/chart batch/logs"
    if [[ "${got}" != "${want}" ]]; then
        fail "${config}: logs/newrelic_logs' processors are '${got}', want '${want}'"
    fi
done
render otel/gateway/collector gateway-nr-ldm-nointerval "${common[@]}" --set targets.newrelic.lowDataMode.enabled=true \
    --set targets.newrelic.lowDataMode.metricsInterval= --set 'targets.newrelic.lowDataMode.dropMetrics=null'
if [[ "$(pipelines_with gateway-nr-ldm-nointerval interval/newrelic_low_data)$(pipelines_with gateway-nr-ldm-nointerval filter/newrelic_low_data_metrics)" != "" ]]; then
    fail "gateway-nr-ldm-nointerval: the metrics processors are used without metricsInterval and dropMetrics"
fi
if helm template test "${ROOT}/otel/gateway/collector" --set clusterName=ci "${common[@]}" \
    --set targets.newrelic.lowDataMode.enabled=true --set targets.newrelic.lowDataMode.logs.minSeverity=LOUD >/dev/null 2>&1; then
    fail "targets.newrelic.lowDataMode.logs.minSeverity=LOUD renders, want an error"
fi

echo "Running filter/newrelic_low_data_metrics on sample metrics"
jq -nc '{resourceMetrics: [{resource: {attributes: []}, scopeMetrics: [{metrics: [
    "apiserver_request_total", "etcd_request_duration_seconds", "workqueue_depth", "go_goroutines",
    "process_cpu_seconds_total", "process.cpu.utilization", "k8s.pod.cpu.usage", "kube_pod_info",
    "container_cpu_usage_seconds_total", "otelcol_exporter_queue_size"] |
    map({name: ., gauge: {dataPoints: [{timeUnixNano: "1700000000000000000", asDouble: 1}]}})}]}]}' \
    > "${WORK}/ldm-metrics-input.json"
if run_processor gateway-nr-vm-loki-ldm filter/newrelic_low_data_metrics "${WORK}/ldm-metrics-input.json"; then
    got="$(jq -r '.resourceMetrics[].scopeMetrics[].metrics[].name' "${WORK}/newrelic_low_data_metrics.out.json" | sort | tr '\n' ' ')"
    want="container_cpu_usage_seconds_total k8s.pod.cpu.usage kube_pod_info otelcol_exporter_queue_size process.cpu.utilization "
    if [[ "${got}" != "${want}" ]]; then
        fail "filter/newrelic_low_data_metrics: sent '${got}', want '${want}'"
    fi
fi

echo "Running filter/newrelic_low_data_logs on sample logs and Kubernetes events"
# Each record's id attribute names it, its body is the text. Severity number 9 is INFO, 13 WARN, 17 ERROR, 0 none
jq -nc '{resourceLogs: [{resource: {attributes: []}, scopeLogs: [{logRecords: [
    ["normal-event", 9, "Normal"], ["warning-event", 13, "Warning"], ["error", 17, "ERROR"], ["debug", 5, "DEBUG"],
    ["unparsed-info", 0, "INFO started"], ["unparsed-error", 0, "level=error msg=failed"],
    ["unparsed-warning", 0, "Warning: deprecated"], ["unparsed-exception", 0, "java.lang.NullPointerException"],
    ["unparsed-terrorist", 0, "terrorist"]] |
    map({timeUnixNano: "1700000000000000000", severityNumber: .[1], severityText: .[2],
         body: {stringValue: .[2]}, attributes: [{key: "id", value: {stringValue: .[0]}}]})}]}]}' \
    > "${WORK}/ldm-logs-input.json"
if run_processor gateway-nr-vm-loki-ldm filter/newrelic_low_data_logs "${WORK}/ldm-logs-input.json" logs; then
    got="$(jq -r '.resourceLogs[].scopeLogs[].logRecords[].attributes[] | select(.key == "id") | .value.stringValue' \
        "${WORK}/newrelic_low_data_logs.out.json" | sort | tr '\n' ' ')"
    want="error unparsed-error unparsed-exception unparsed-warning warning-event "
    if [[ "${got}" != "${want}" ]]; then
        fail "filter/newrelic_low_data_logs: sent '${got}', want '${want}'"
    fi
fi

# A StatefulSet's volumeClaimTemplates are immutable, so otel-gateway's and otel-forwarder's pre-upgrade and
# pre-rollback hooks delete the StatefulSet and its pods, not orphaning them, when the release's differ from the live
# ones, pc-dae/observability#49 and #51
# recreate_want <prefix> <name>: the volumeClaimTemplates <prefix>-recreate-statefulset's script expects, from
# ${WORK}/<name>-manifests.yaml
function recreate_want() {
    P="$1-recreate-statefulset" yq 'select(.kind == "Job" and .metadata.name == env(P)) |
        .spec.template.spec.containers[0].command[2]' "${WORK}/$2-manifests.yaml" | sed -n 's/^WANT="\(.*\)"$/\1/p'
}
# sts_claims <name>: the rendered StatefulSet's volumeClaimTemplates, in the format the hook compares
function sts_claims() {
    yq -r 'select(.kind == "StatefulSet") | .spec.volumeClaimTemplates[] |
        .metadata.name + ":" + .spec.resources.requests.storage + ":" + (.spec.storageClassName // "")' \
        "${WORK}/$1-manifests.yaml" | tr '\n' ' ' | sed 's/ $//'
}
# check_recreate <prefix> <name>...: each render's hook expects the StatefulSet's volumeClaimTemplates, and its four
# resources are pre-upgrade and pre-rollback hooks
function check_recreate() {
    local prefix="$1" name want got kind hook
    shift
    for name in "$@"; do
        want="$(recreate_want "${prefix}" "${name}")"
        got="$(sts_claims "${name}")"
        if [[ -z "${want}" || "${want}" != "${got}" ]]; then
            fail "${name}: the hook expects volumeClaimTemplates '${want}', the StatefulSet has '${got}'"
        fi
        for kind in ServiceAccount Role RoleBinding Job; do
            hook="$(K="${kind}" P="${prefix}-recreate-statefulset" yq 'select(.kind == env(K) and
                .metadata.name == env(P)) | .metadata.annotations["helm.sh/hook"]' "${WORK}/${name}-manifests.yaml")"
            if [[ "${hook}" != "pre-upgrade,pre-rollback" ]]; then
                fail "${name}: ${kind} ${prefix}-recreate-statefulset is hook '${hook}', want pre-upgrade,pre-rollback"
            fi
        done
    done
}
# check_recreate_off <prefix> <name>: the render, with recreateStatefulSet.enabled=false, has no hook
function check_recreate_off() {
    if [[ -n "$(P="$1-recreate-statefulset" yq 'select(.metadata.name == env(P)) | .kind' "${WORK}/$2-manifests.yaml")" ]]; then
        fail "$2: recreateStatefulSet.enabled=false still renders the hook"
    fi
}
# The hook's script, with a kubectl stub that returns the live StatefulSet's volumeClaimTemplates, empty when it
# doesn't exist, and records the commands
mkdir -p "${WORK}/recreate"
cat > "${WORK}/recreate/kubectl" <<'STUB'
#!/bin/sh
echo "$*" >> "${STUB_LOG}"
case "$1" in
    get) printf '%s' "${STUB_LIVE}" ;;
    delete) exit 0 ;;
    *) exit 2 ;;
esac
STUB
chmod +x "${WORK}/recreate/kubectl"
# recreate_script <prefix> <name>: writes the hook's script, as rendered in <name>, to ${WORK}/recreate/<prefix>.sh,
# calling the stub
function recreate_script() {
    P="$1-recreate-statefulset" yq 'select(.kind == "Job" and .metadata.name == env(P)) |
        .spec.template.spec.containers[0].command[2]' "${WORK}/$2-manifests.yaml" |
        sed "s#/bin/kubectl#${WORK}/recreate/kubectl#g" > "${WORK}/recreate/$1.sh"
    # The stub doesn't evaluate the jsonpath, so check it reads the live templates in the format WANT has
    # shellcheck disable=SC2016
    if ! grep -qF '{range .spec.volumeClaimTemplates[*]}{.metadata.name}:{.spec.resources.requests.storage}:{.spec.storageClassName}{" "}{end}' \
        "${WORK}/recreate/$1.sh"; then
        fail "$2: $1-recreate-statefulset doesn't read the live name:size:storageClassName of each volumeClaimTemplate"
    fi
}
# recreate_run <prefix> <live> <want deleted>: runs ${WORK}/recreate/<prefix>.sh against the live volumeClaimTemplates
function recreate_run() {
    local prefix="$1" live="$2" deleted="$3" log="${WORK}/recreate/kubectl.log"
    rm -f "${log}"
    if ! STUB_LOG="${log}" STUB_LIVE="${live}" sh "${WORK}/recreate/${prefix}.sh" >"${WORK}/recreate/out.log" 2>&1; then
        cat "${WORK}/recreate/out.log" >&2
        fail "${prefix}-recreate-statefulset with live '${live}': the script failed"
        return
    fi
    if [[ "${deleted}" == true ]]; then
        if ! grep -qx "delete statefulset ${prefix}-collector -n otel --cascade=foreground --wait=true --timeout=480s" "${log}"; then
            fail "${prefix}-recreate-statefulset with live '${live}': didn't delete the StatefulSet with --cascade=foreground: $(cat "${log}")"
        fi
    elif grep -q '^delete' "${log}"; then
        fail "${prefix}-recreate-statefulset with live '${live}': deleted the StatefulSet, want it left"
    fi
}

echo "Checking otel-gateway's recreate-statefulset hook"
# The switch the hook is for, VictoriaMetrics to Mimir, and other storage changes
manifests otel/gateway/collector recreate-vm "${gateway[@]}"
manifests otel/gateway/collector recreate-mimir "${gateway[@]}" --set targets.victoriametrics.enabled=false \
    --set targets.mimir.enabled=true
manifests otel/gateway/collector recreate-both-loki "${gateway[@]}" --set targets.mimir.enabled=true \
    --set targets.loki.enabled=true --set storage.storageClassName=gp3 --set metrics.mimir.storage.size=7Gi
check_recreate gateway recreate-vm recreate-mimir recreate-both-loki
if [[ "$(recreate_want gateway recreate-vm)" != "otel-logs-storage:5Gi: otel-metrics-storage:5Gi: otel-victoriametrics-storage:5Gi:" ||
    "$(recreate_want gateway recreate-mimir)" != "otel-logs-storage:5Gi: otel-metrics-storage:5Gi: otel-mimir-storage:5Gi:" ]]; then
    fail "recreate-vm, recreate-mimir: the hook expects '$(recreate_want gateway recreate-vm)' and '$(recreate_want gateway recreate-mimir)'"
fi
# New Relic logs' persistent queue is in the logs store, so the hook expects the larger logs PVC too
manifests otel/gateway/collector recreate-nrlogs --set clusterType=k8s --set targets.newrelic.logs.enabled=true \
    --set logs.newrelic.MiBPerMinute=100
check_recreate gateway recreate-nrlogs
if [[ "$(recreate_want gateway recreate-nrlogs)" != "otel-logs-storage:10Gi: otel-metrics-storage:5Gi:" ]]; then
    fail "recreate-nrlogs: the hook expects '$(recreate_want gateway recreate-nrlogs)', want otel-logs-storage:10Gi: otel-metrics-storage:5Gi:"
fi
manifests otel/gateway/collector recreate-off "${gateway[@]}" --set recreateStatefulSet.enabled=false
check_recreate_off gateway recreate-off
recreate_script gateway recreate-mimir
recreate_run gateway "" false
recreate_run gateway "$(recreate_want gateway recreate-mimir) " false
recreate_run gateway "$(recreate_want gateway recreate-vm) " true
recreate_run gateway "otel-logs-storage:5Gi: otel-metrics-storage:5Gi: otel-mimir-storage:10Gi: " true
recreate_run gateway "otel-logs-storage:5Gi:gp3 otel-metrics-storage:5Gi:gp3 otel-mimir-storage:5Gi:gp3 " true

echo "Checking otel-forwarder's recreate-statefulset hook"
# Turning the VictoriaMetrics and Loki targets on and off, and other storage changes
forwarder=(--set mceDnsSuffix=example.com --set targets.splunk.enabled=false --set targets.newrelic.enabled=false)
manifests otel/forwarder/collector recreate-fwd-none "${forwarder[@]}"
manifests otel/forwarder/collector recreate-fwd-vm "${forwarder[@]}" --set targets.victoriametrics.enabled=true
manifests otel/forwarder/collector recreate-fwd-loki "${forwarder[@]}" --set targets.loki.enabled=true
manifests otel/forwarder/collector recreate-fwd-vm-loki "${forwarder[@]}" --set targets.victoriametrics.enabled=true \
    --set targets.loki.enabled=true --set storage.storageClassName=gp3 --set metrics.victoriametrics.storage.size=7Gi
manifests otel/forwarder/collector recreate-fwd-crc "${forwarder[@]}" --set clusterType=crc \
    --set targets.victoriametrics.enabled=true
check_recreate forwarder recreate-fwd-none recreate-fwd-vm recreate-fwd-loki recreate-fwd-vm-loki recreate-fwd-crc
if [[ "$(recreate_want forwarder recreate-fwd-none)" != "otel-logs-storage:50Gi: otel-metrics-storage:50Gi:" ||
    "$(recreate_want forwarder recreate-fwd-vm)" != "otel-logs-storage:50Gi: otel-metrics-storage:50Gi: otel-victoriametrics-storage:5Gi:" ||
    "$(recreate_want forwarder recreate-fwd-loki)" != "otel-logs-storage:50Gi: otel-metrics-storage:50Gi: otel-loki-storage:5Gi:" ]]; then
    fail "recreate-fwd-none, recreate-fwd-vm, recreate-fwd-loki: the hook expects '$(recreate_want forwarder recreate-fwd-none)', '$(recreate_want forwarder recreate-fwd-vm)' and '$(recreate_want forwarder recreate-fwd-loki)'"
fi
if [[ "$(P=forwarder-recreate-statefulset yq 'select(.kind == "Role" and .metadata.name == env(P)) |
    .rules[0].resourceNames[0]' "${WORK}/recreate-fwd-vm-manifests.yaml")" != "forwarder-collector" ||
    "$(yq 'select(.kind == "StatefulSet") | .metadata.name' "${WORK}/recreate-fwd-vm-manifests.yaml")" != "forwarder-collector" ]]; then
    fail "recreate-fwd-vm: the forwarder hook's Role isn't limited to the forwarder-collector StatefulSet"
fi
# The forwarder's New Relic logs queue is in its logs store too
manifests otel/forwarder/collector recreate-fwd-nrlogs "${forwarder[@]}" --set targets.newrelic.enabled=true \
    --set targets.newrelic.logs.enabled=true --set logs.newrelic.MiBPerMinute=1000
check_recreate forwarder recreate-fwd-nrlogs
if [[ "$(recreate_want forwarder recreate-fwd-nrlogs)" != "otel-logs-storage:74Gi: otel-metrics-storage:50Gi:" ]]; then
    fail "recreate-fwd-nrlogs: the hook expects '$(recreate_want forwarder recreate-fwd-nrlogs)', want otel-logs-storage:74Gi: otel-metrics-storage:50Gi:"
fi
manifests otel/forwarder/collector recreate-fwd-off "${forwarder[@]}" --set recreateStatefulSet.enabled=false
check_recreate_off forwarder recreate-fwd-off
recreate_script forwarder recreate-fwd-vm
recreate_run forwarder "" false
recreate_run forwarder "$(recreate_want forwarder recreate-fwd-vm) " false
recreate_run forwarder "$(recreate_want forwarder recreate-fwd-none) " true
recreate_run forwarder "$(recreate_want forwarder recreate-fwd-vm-loki) " true
recreate_run forwarder "otel-logs-storage:50Gi: otel-metrics-storage:50Gi: otel-victoriametrics-storage:10Gi: " true
recreate_run forwarder "otel-logs-storage:50Gi:gp3 otel-metrics-storage:50Gi:gp3 otel-victoriametrics-storage:5Gi:gp3 " true

echo "Checking targets.newrelic.logs, the logs to New Relic"
export NEW_RELIC_LICENSE_KEY=test-key SPLUNK_HEC_TOKEN=test-token OTEL_MCE_DNS_SUFFIX=apps.example.com
nrlogs=(--set targets.newrelic.logs.enabled=true)
fwd=(--set mode=forward --set mceDnsSuffix=apps.example.com)
render otel/gateway/collector gateway-k8s-default --set clusterType=k8s
render otel/gateway/collector gateway-k8s-nrlogs "${common[@]}" --set clusterType=k8s "${nrlogs[@]}"
render otel/gateway/collector gateway-k8s-all --set clusterType=k8s --set targets.loki.enabled=true "${nrlogs[@]}" \
    --set hostSuffix=-x --set debug.enabled=true --set pipelines.newrelic_logs.debug=true
render otel/gateway/collector gateway-osc-nrlogs "${common[@]}" --set clusterType=osc "${nrlogs[@]}" --set auditLogging=true
render otel/gateway/collector gateway-osc-nrlogs-forward "${common[@]}" --set clusterType=osc "${nrlogs[@]}" "${fwd[@]}"
render otel/forwarder/collector forwarder-default --set clusterType=k8s --set mceDnsSuffix=apps.example.com
render otel/forwarder/collector forwarder-nrlogs --set clusterType=k8s --set mceDnsSuffix=apps.example.com "${nrlogs[@]}"
render otel/node/collector node-k8s-nrlogs "${common[@]}" --set clusterType=k8s "${nrlogs[@]}"
for mode in direct forward both; do
    helm template test "${ROOT}/otel/host/config" --set mode="${mode}" --set mceDnsSuffix=apps.example.com \
        --set paths.storage="${WORK}/host-storage" "${nrlogs[@]}" > "${WORK}/host-${mode}-nrlogs.yaml"
    if ! "${OTELCOL}" validate --config="${WORK}/host-${mode}-nrlogs.yaml" >"${WORK}/host-${mode}-nrlogs-validate.log" 2>&1; then
        cat "${WORK}/host-${mode}-nrlogs-validate.log" >&2
        fail "host-${mode}-nrlogs: otelcol-contrib validate"
    fi
done

# yq_is <config> <expression> <want>: the expression's value in the rendered config
function yq_is() {
    local got
    got="$(yq -o=json -I0 "$2" "${WORK}/$1.yaml")"
    if [[ "${got}" != "$3" ]]; then
        fail "$1: $2 is ${got}, want $3"
    fi
}
# Off by default, nothing sends logs to New Relic but the Kubernetes events
yq_is gateway-k8s-default '.service.pipelines | has("logs/newrelic_logs")' false
yq_is gateway-k8s-default '.exporters | has("otlp_http/newrelic_container_logs")' false
yq_is forwarder-default '.service.pipelines["logs/newrelic"].exporters' '["otlp_http/newrelic"]'
yq_is node-osc-nr '.service.pipelines | has("logs")' false
# On, with only New Relic taking the logs
yq_is node-k8s-nrlogs '.service.pipelines.logs.exporters' '["otlp_http/logs"]'
yq_is gateway-k8s-nrlogs '.service.pipelines["logs/cluster_logs"].exporters' '["forward/newrelic_logs"]'
yq_is gateway-k8s-nrlogs '.service.pipelines["logs/newrelic_logs"].exporters' '["otlp_http/newrelic_container_logs"]'
yq_is gateway-k8s-nrlogs '.exporters["otlp_http/newrelic_container_logs"].sending_queue.storage' '"file_storage/logs"'
yq_is gateway-osc-nrlogs '.service.pipelines["logs/clf_logs"].exporters' '["forward/logs"]'
yq_is gateway-osc-nrlogs '.service.pipelines["logs/clf_audit_logs"].exporters' '["forward/newrelic_logs"]'
yq_is gateway-osc-nrlogs '.service.pipelines["logs/controlplane_logs"].exporters' '["forward/newrelic_logs"]'
yq_is gateway-osc-nrlogs-forward '.service.pipelines["logs/newrelic_logs"].exporters' '["otlp_http/forward_newrelic_container_logs"]'
yq_is gateway-osc-nrlogs-forward '.exporters["otlp_http/forward_newrelic_container_logs"].endpoint' '"https://otel-newrelic-logs.apps.example.com"'
yq_is forwarder-nrlogs '.service.pipelines["logs/newrelic"].exporters' '["otlp_http/newrelic_logs"]'
yq_is host-forward-nrlogs '.exporters["otlp_http/forward_newrelic_logs"].endpoint' '"https://otel-newrelic-logs.apps.example.com"'
yq_is host-both-nrlogs '.service.pipelines["logs/journald"].exporters' \
    '["otlp_http/forward_logs","otlp_http/forward_newrelic_logs","splunk_hec","otlp_http/newrelic_logs"]'
# With Splunk and Loki too, each gets the logs
yq_is gateway-k8s-all '.service.pipelines["logs/cluster_logs"].exporters' \
    '["forward/splunk","forward/loki","forward/newrelic_logs"]'
yq_is gateway-k8s-all '.service.pipelines["logs/newrelic_logs"].processors' \
    '["memory_limiter","transform/add_pipeline_newrelic_logs","resource/newrelic_logs","resource/chart","transform/log_node_name_suffix","transform/log_resource_node_name_suffix","batch/logs"]'
# targets.newrelic.logs without targets.newrelic sends nothing to New Relic. The Splunk logs pipeline still validates
# without New Relic, its resource/chart processor isn't only defined with the New Relic processors
render otel/gateway/collector gateway-k8s-nrlogs-no-nr --set clusterType=k8s --set targets.newrelic.enabled=false "${nrlogs[@]}"
yq_is gateway-k8s-nrlogs-no-nr '.service.pipelines | has("logs/newrelic_logs")' false
yq_is gateway-k8s-nrlogs-no-nr '.service.pipelines["logs/splunk"].exporters' '["splunk_hec"]'

echo "Sending a sample container log through the gateway's New Relic logs processor and exporter"
nr="${WORK}/newrelic-logs"
mkdir -p "${nr}"
# otlpjsonfile reads a JSON document per line
jq -c . > "${nr}/input.json" <<'EOF_LOG'
{"resourceLogs": [{"resource": {"attributes": [
  {"key": "k8s.namespace.name", "value": {"stringValue": "voters"}},
  {"key": "k8s.pod.name", "value": {"stringValue": "voters-api-0"}},
  {"key": "k8s.container.name", "value": {"stringValue": "api"}},
  {"key": "com.splunk.sourcetype", "value": {"stringValue": "kube:container:api"}},
  {"key": "com.splunk.source", "value": {"stringValue": "/var/log/pods/voters_voters-api-0_uid/api/0.log"}}]},
  "scopeLogs": [{"logRecords": [{"timeUnixNano": "1700000000000000000", "severityText": "ERROR",
    "body": {"stringValue": "vote rejected"}}]}]}]}
EOF_LOG
# A server that accepts OTLP/HTTP JSON, gzip compressed or not, and logs each request's path, api-key header and body
cat > "${nr}/server.py" <<'EOF_PY'
import gzip, http.server, json, sys
out = sys.argv[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers.get("Content-Encoding") == "gzip":  # The exporter's default compression
            body = gzip.decompress(body)
        with open(out, "a") as f:
            f.write(json.dumps({"path": self.path, "api_key": self.headers.get("api-key"),
                                "body": json.loads(body)}) + "\n")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b"{}")
    def log_message(self, *args):
        pass
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
EOF_PY
python3 -I "${nr}/server.py" "${nr}/requests.jsonl" > "${nr}/port" &
server_pid=$!
for _ in $(seq 1 20); do
    if [[ -s "${nr}/port" ]]; then break; fi
    sleep 0.25
done
# The rendered processor and exporter, the exporter sending JSON to the local server without the persistent queue
yq '.processors["resource/newrelic_logs"]' "${WORK}/gateway-k8s-nrlogs.yaml" > "${nr}/processor.yaml"
PORT="$(cat "${nr}/port")" yq '.exporters["otlp_http/newrelic_container_logs"] |
    .endpoint = "http://127.0.0.1:" + env(PORT) | .encoding = "json" | del(.sending_queue.storage)' \
    "${WORK}/gateway-k8s-nrlogs.yaml" > "${nr}/exporter.yaml"
cat > "${nr}/config.yaml" <<EOF_CONFIG
receivers:
  otlpjsonfile:
    include: [${nr}/input.json]
    start_at: beginning
processors:
  resource/newrelic_logs: \${file:${nr}/processor.yaml}
exporters:
  otlp_http/newrelic_container_logs: \${file:${nr}/exporter.yaml}
service:
  telemetry:
    metrics:
      level: none
  pipelines:
    logs:
      receivers: [otlpjsonfile]
      processors: [resource/newrelic_logs]
      exporters: [otlp_http/newrelic_container_logs]
EOF_CONFIG
"${OTELCOL}" --config="${nr}/config.yaml" >"${nr}/collector.log" 2>&1 &
collector_pid=$!
for _ in $(seq 1 60); do
    if [[ -s "${nr}/requests.jsonl" ]]; then break; fi
    sleep 0.5
done
kill "${collector_pid}" "${server_pid}" 2>/dev/null || true
wait "${collector_pid}" "${server_pid}" 2>/dev/null || true
collector_pid=""
server_pid=""
if [[ ! -s "${nr}/requests.jsonl" ]]; then
    cat "${nr}/collector.log" >&2
    fail "newrelic logs: nothing sent to the local server"
else
    got="$(head -1 "${nr}/requests.jsonl" | jq -r '[.path, .api_key,
        (.body.resourceLogs[0].resource.attributes | map(.key + "=" + .value.stringValue) | sort | join(",")),
        .body.resourceLogs[0].scopeLogs[0].logRecords[0].body.stringValue] | join(" ")')"
    want="/v1/logs test-key cluster.role=hst,k8s.cluster.name=ci,k8s.container.name=api,k8s.namespace.name=voters,k8s.pod.name=voters-api-0 vote rejected"
    if [[ "${got}" != "${want}" ]]; then
        fail "newrelic logs: sent '${got}', want '${want}'"
    fi
fi

echo "Checking otel-gateway's traces, targets.tempo and targets.newrelic.traces"
tempo=(--set targets.tempo.enabled=true)
nrtraces=(--set targets.newrelic.traces.enabled=true)
# Off by default: no traces receiver, pipelines or ports, and the self metrics' filter is unchanged
yq_is gateway-k8s-default '.receivers | has("otlp/traces")' false
yq_is gateway-k8s-default '[.service.pipelines | keys | .[] | select(test("^traces"))]' '[]'
if grep -Eq 'containerPort: 431[78]$|port: 431[78]$' "${WORK}/gateway-k8s-default-manifests.yaml"; then
    fail "gateway-k8s-default: the traces ports, 4317 and 4318, are open with no traces target"
fi
if grep -q 'otelcol_exporter_sent_spans' "${WORK}/gateway-k8s-default.yaml"; then
    fail "gateway-k8s-default: the self metrics keep the spans' counters with no traces target"
fi
# Tempo only
render otel/gateway/collector gateway-k8s-tempo "${common[@]}" --set clusterType=k8s --set targets.newrelic.enabled=false \
    --set targets.victoriametrics.enabled=true "${tempo[@]}"
yq_is gateway-k8s-tempo '[.service.pipelines | keys | .[] | select(test("^traces"))]' '["traces/tempo"]'
yq_is gateway-k8s-tempo '.service.pipelines["traces/tempo"]' \
    '{"receivers":["otlp/traces"],"processors":["memory_limiter","k8sattributes","resource/cluster","batch/traces"],"exporters":["otlp_http/tempo"]}'
yq_is gateway-k8s-tempo '.receivers["otlp/traces"].protocols | [.grpc.endpoint, .http.endpoint]' '["0.0.0.0:4317","0.0.0.0:4318"]'
yq_is gateway-k8s-tempo '.exporters["otlp_http/tempo"] | [.endpoint, .sending_queue.queue_size, (.sending_queue | has("storage"))]' \
    '["http://tempo.tempo.svc:4318",1000,false]'
# kind <name> <kind> [<metadata.name>]: the manifest of that kind, and name, in ${WORK}/<name>-<kind>.yaml
function kind() {
    K="$2" N="${3:--}" yq 'select(.kind == strenv(K) and (strenv(N) == "-" or .metadata.name == strenv(N)))' \
        "${WORK}/$1-manifests.yaml" > "${WORK}/$1-$2.yaml"
}
kind gateway-k8s-tempo Service gateway-collector
kind gateway-k8s-tempo StatefulSet
yq_is gateway-k8s-tempo-Service '[.spec.ports[] | select(.port == 4317 or .port == 4318) | .name]' '["otlp-grpc","otlp-http"]'
yq_is gateway-k8s-tempo-StatefulSet \
    '[.spec.template.spec.containers[0].ports[] | select(.containerPort == 4317 or .containerPort == 4318) | .name]' \
    '["otlp-grpc","otlp-http"]'
if ! grep -q 'otelcol_exporter_sent_spans' "${WORK}/gateway-k8s-tempo.yaml"; then
    fail "gateway-k8s-tempo: the self metrics don't keep the spans' counters"
fi
# Tempo and New Relic, with sampling, and Tempo's auth and TLS. The sampler is only in the New Relic pipeline
render otel/gateway/collector gateway-k8s-traces "${common[@]}" --set clusterType=k8s "${tempo[@]}" "${nrtraces[@]}" \
    --set targets.newrelic.traces.samplingPercentage=25 --set targets.tempo.auth.type=basic \
    --set targets.tempo.tls.caConfigMap=tempo-ca --set targets.tempo.endpoint=https://tempo.example.com
yq_is gateway-k8s-traces '[.service.pipelines | keys | .[] | select(test("^traces"))] | sort' '["traces/newrelic","traces/tempo"]'
yq_is gateway-k8s-traces '.service.pipelines["traces/newrelic"].processors' \
    '["memory_limiter","probabilistic_sampler/newrelic_traces","k8sattributes","resource/cluster","batch/traces"]'
yq_is gateway-k8s-traces '.service.pipelines["traces/newrelic"].exporters' '["otlp_http/newrelic_traces"]'
yq_is gateway-k8s-traces '.processors["probabilistic_sampler/newrelic_traces"].sampling_percentage' '25'
# shellcheck disable=SC2016 # The collector's own ${env:...} reference, not a shell expansion
yq_is gateway-k8s-traces '.exporters["otlp_http/newrelic_traces"] | [.endpoint, .headers["api-key"]]' \
    '["https://otlp.eu01.nr-data.net:4318","${env:NEW_RELIC_LICENSE_KEY}"]'
yq_is gateway-k8s-traces '.exporters["otlp_http/tempo"] | [.auth.authenticator, .tls.ca_file]' \
    '["basicauth/tempo","/etc/otelcol/tls/tempo/ca/ca.crt"]'
kind gateway-k8s-traces StatefulSet
yq_is gateway-k8s-traces-StatefulSet '[.spec.template.spec.containers[0].env[] | select(.name | test("^TEMPO_")) | .name]' \
    '["TEMPO_PASSWORD","TEMPO_USERNAME"]'
yq_is gateway-k8s-traces-StatefulSet '[.spec.template.spec.volumes[] | select(.name == "tempo-ca") | .configMap.name]' \
    '["tempo-ca"]'
# New Relic's traces at 100%, the default, have no sampler. targets.newrelic.traces without targets.newrelic sends none
render otel/gateway/collector gateway-k8s-nrtraces "${common[@]}" --set clusterType=k8s "${nrtraces[@]}"
yq_is gateway-k8s-nrtraces '.service.pipelines["traces/newrelic"].processors' \
    '["memory_limiter","k8sattributes","resource/cluster","batch/traces"]'
render otel/gateway/collector gateway-k8s-nrtraces-no-nr "${common[@]}" --set clusterType=k8s \
    --set targets.newrelic.enabled=false --set targets.victoriametrics.enabled=true "${nrtraces[@]}"
yq_is gateway-k8s-nrtraces-no-nr '.receivers | has("otlp/traces")' false
# Refused: traces in forward mode, and a sampling percentage out of range
if helm template test "${ROOT}/otel/gateway/collector" --set clusterName=ci "${common[@]}" "${tempo[@]}" "${fwd[@]}" \
    >/dev/null 2>&1; then
    fail "gateway: targets.tempo renders in forward mode, want an error"
fi
for bad in 0 101; do
    if helm template test "${ROOT}/otel/gateway/collector" --set clusterName=ci "${common[@]}" "${nrtraces[@]}" \
        --set targets.newrelic.traces.samplingPercentage="${bad}" >/dev/null 2>&1; then
        fail "gateway: targets.newrelic.traces.samplingPercentage=${bad} renders, want an error"
    fi
done

echo "Sending a sample trace through the gateway's traces receiver, processors and Tempo exporter"
tr="${WORK}/traces"
mkdir -p "${tr}"
python3 -I "${WORK}/newrelic-logs/server.py" "${tr}/requests.jsonl" > "${tr}/port" &
server_pid=$!
for _ in $(seq 1 20); do
    if [[ -s "${tr}/port" ]]; then break; fi
    sleep 0.25
done
# The rendered receiver, on a free local port, and processors, and the exporter sending JSON to the local server.
# k8sattributes needs the Kubernetes API, so it isn't run
receiver_port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
P="${receiver_port}" yq '.receivers["otlp/traces"] | del(.protocols.grpc) | .protocols.http.endpoint = "127.0.0.1:" + env(P)' \
    "${WORK}/gateway-k8s-tempo.yaml" > "${tr}/receiver.yaml"
yq '.processors["resource/cluster"]' "${WORK}/gateway-k8s-tempo.yaml" > "${tr}/resource.yaml"
yq '.processors["batch/traces"]' "${WORK}/gateway-k8s-tempo.yaml" > "${tr}/batch.yaml"
PORT="$(cat "${tr}/port")" yq '.exporters["otlp_http/tempo"] | .endpoint = "http://127.0.0.1:" + env(PORT) | .encoding = "json"' \
    "${WORK}/gateway-k8s-tempo.yaml" > "${tr}/exporter.yaml"
cat > "${tr}/config.yaml" <<EOF_CONFIG
receivers:
  otlp/traces: \${file:${tr}/receiver.yaml}
processors:
  resource/cluster: \${file:${tr}/resource.yaml}
  batch/traces: \${file:${tr}/batch.yaml}
exporters:
  otlp_http/tempo: \${file:${tr}/exporter.yaml}
service:
  telemetry:
    metrics:
      level: none
  pipelines:
    traces:
      receivers: [otlp/traces]
      processors: [resource/cluster, batch/traces]
      exporters: [otlp_http/tempo]
EOF_CONFIG
"${OTELCOL}" --config="${tr}/config.yaml" >"${tr}/collector.log" 2>&1 &
collector_pid=$!
cat > "${tr}/trace.json" <<'EOF_TRACE'
{"resourceSpans": [{"resource": {"attributes": [{"key": "service.name", "value": {"stringValue": "voters-api"}}]},
  "scopeSpans": [{"spans": [{"traceId": "5b8efff798038103d269b633813fc60c", "spanId": "eee19b7ec3c1b174",
    "name": "POST /votes", "kind": 2, "startTimeUnixNano": "1700000000000000000", "endTimeUnixNano": "1700000001000000000"}]}]}]}
EOF_TRACE
sent=""
for _ in $(seq 1 40); do
    if curl -sf -o /dev/null -H 'Content-Type: application/json' --data @"${tr}/trace.json" \
        "http://127.0.0.1:${receiver_port}/v1/traces"; then sent=true; break; fi
    sleep 0.25
done
for _ in $(seq 1 40); do
    if [[ -s "${tr}/requests.jsonl" ]]; then break; fi
    sleep 0.25
done
kill "${collector_pid}" "${server_pid}" 2>/dev/null || true
wait "${collector_pid}" "${server_pid}" 2>/dev/null || true
collector_pid=""
server_pid=""
if [[ -z "${sent}" ]]; then
    cat "${tr}/collector.log" >&2
    fail "traces: the gateway's otlp/traces receiver didn't accept the trace"
elif [[ ! -s "${tr}/requests.jsonl" ]]; then
    cat "${tr}/collector.log" >&2
    fail "traces: nothing sent to the local server"
else
    got="$(head -1 "${tr}/requests.jsonl" | jq -r '[.path,
        (.body.resourceSpans[0].resource.attributes | map(.key + "=" + .value.stringValue) | sort | join(",")),
        .body.resourceSpans[0].scopeSpans[0].spans[0].traceId] | join(" ")')"
    want="/v1/traces k8s.cluster.name=ci,service.name=voters-api 5b8efff798038103d269b633813fc60c"
    if [[ "${got}" != "${want}" ]]; then
        fail "traces: sent '${got}', want '${want}'"
    fi
fi

if ((failures > 0)); then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "All otel collector checks passed"
