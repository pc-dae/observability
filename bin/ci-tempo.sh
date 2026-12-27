#!/usr/bin/env bash

# Checks the tempo chart, for CI, see .github/workflows/ci.yaml:
# - it lints and renders a Flux HelmRelease of the upstream tempo chart, whose appVersion is the chart's, with the local
#   settings mapped onto the upstream values: resources, GOMEMLIMIT, retention, storage, only the OTLP receivers, no
#   usage reporting, and the metrics generator when enabled
# - OpenShift gets no fixed user, and the corporate mirror and pull secret are used
# - the upstream chart, rendered with the HelmRelease's values, passes kubeconform, and has the tempo Service on the
#   ports the otel gateway and Grafana use, 4318 and 3200
# - Tempo runs with the rendered config, from its release at the chart's appVersion, with the metrics generator off and
#   on, accepts a trace pushed with OTLP/HTTP, as the otel gateway's otlp_http/tempo exporter sends it, and returns it
#   by its trace ID, as Grafana's Tempo data source asks for it
# Needs helm, yq, jq and curl. Downloads kubeconform KUBECONFORM_VERSION unless KUBECONFORM is set to its path, and
# Tempo, checked against its release's checksums, unless TEMPO is set to its path.
# Usage: bin/ci-tempo.sh
# Version: 1.0

set -euo pipefail

KUBECONFORM_VERSION="${KUBECONFORM_VERSION:-v0.8.0}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART="${ROOT}/tempo/tempo"

work="$(mktemp -d)"
tempo_pid=""
function cleanup() {
    if [[ -n "${tempo_pid}" ]]; then kill "${tempo_pid}" 2>/dev/null || true; fi
    rm -rf "${work}"
}
trap cleanup EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# check <description> <jq expression, true when the check passes, on the YAML file as JSON> <file>
function check() {
    if [[ "$(yq -o json -I0 '.' "$3" | jq -r "$2")" == "true" ]]; then
        echo "ok: $1"
    else
        fail "$1"
    fi
}

case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64 | arm64) arch=arm64 ;; *) arch="$(uname -m)" ;; esac

helm dependency build "${CHART}" >/dev/null
helm lint "${CHART}"

repo="$(yq -r .upstream.tempo.repository "${CHART}/values.yaml")"
upstream_version="$(yq -r .upstream.tempo.version "${CHART}/values.yaml")"
version="$(yq -r .appVersion "${CHART}/Chart.yaml")"
helm pull tempo --repo "${repo}" --version "${upstream_version}" --untar --untardir "${work}/upstream" >/dev/null
if [[ "$(yq -r .appVersion "${work}/upstream/tempo/Chart.yaml")" == "${version}" ]]; then
    echo "ok: the chart's appVersion, ${version}, is the upstream chart's"
else
    fail "the chart's appVersion, ${version}, isn't the upstream chart's, $(yq -r .appVersion "${work}/upstream/tempo/Chart.yaml")"
fi

# render <name> <helm args...>: the chart's manifests in <name>.yaml, the HelmRelease's values in <name>-values.yaml and
# the upstream chart rendered with them in <name>-upstream.yaml
function render() {
    local name="$1"
    shift
    helm template tempo "${CHART}" -n tempo "$@" >"${work}/${name}.yaml"
    yq 'select(.kind == "HelmRelease") | .spec.values' "${work}/${name}.yaml" >"${work}/${name}-values.yaml"
    helm template tempo-upstream "${work}/upstream/tempo" -n tempo -f "${work}/${name}-values.yaml" \
        >"${work}/${name}-upstream.yaml"
}

echo "--- the HelmRelease, with the defaults"
render default --set clusterType=k8s
yq ea '[.] | map(select(.kind == "HelmRelease" or .kind == "HelmRepository"))' "${work}/default.yaml" >"${work}/default-flux.yaml"
check "a HelmRelease of the upstream chart, tempo-upstream, and its HelmRepository" \
    "map(select(.kind == \"HelmRelease\" and .metadata.name == \"tempo-upstream\" and .spec.chart.spec.version == \"${upstream_version}\")) | length == 1" \
    "${work}/default-flux.yaml"
check "the local settings are mapped onto the upstream values" \
    '.tempo.retention == "72h" and .tempo.resources.limits.memory == "1Gi" and .tempo.resources.requests.memory == "256Mi" and .persistence.enabled == true and .persistence.size == "10Gi" and .fullnameOverride == "tempo"' \
    "${work}/default-values.yaml"
check "GOMEMLIMIT is 85% of the 1Gi limit" \
    '[.tempo.extraEnv[] | select(.name == "GOMEMLIMIT") | .value] == ["870MiB"]' "${work}/default-values.yaml"
check "no usage reporting, no metrics generator" \
    '.tempo.reportingEnabled == false and (.tempo | has("metricsGenerator") | not)' "${work}/default-values.yaml"
yq 'select(.kind == "ConfigMap" and .metadata.name == "tempo") | .data["tempo.yaml"]' "${work}/default-upstream.yaml" \
    >"${work}/default-tempo.yaml"
check "Tempo's config has the OTLP receivers, gRPC and HTTP, and no usage reporting" \
    '.distributor.receivers.otlp.protocols.http.endpoint == "0.0.0.0:4318" and .distributor.receivers.otlp.protocols.grpc.endpoint == "0.0.0.0:4317" and .usage_report.reporting_enabled == false' \
    "${work}/default-tempo.yaml"

render set --set clusterType=k8s --set retention.period=24h --set storage.size=20Gi --set storage.storageClass=gp3 \
    --set goMemLimitPercentage=0 --set metricsGenerator.enabled=true
check "retention, storage and goMemLimitPercentage 0 are used" \
    '.tempo.retention == "24h" and .persistence.size == "20Gi" and .persistence.storageClassName == "gp3" and (.tempo | has("extraEnv") | not)' \
    "${work}/set-values.yaml"
check "the metrics generator writes to VictoriaMetrics, with the service graph and span metrics processors" \
    '.tempo.metricsGenerator.enabled == true and .tempo.metricsGenerator.remoteWriteUrl == "http://vmsingle-vm.victoria-metrics.svc:8428/api/v1/write" and .tempo.overrides.defaults.metrics_generator.processors == ["service-graphs","span-metrics"] and .tempo.overrides.per_tenant_override_config == null' \
    "${work}/set-values.yaml"

render osc --set clusterType=osc --set global.corp.mirrorRegistry=mirror.example.com \
    --set global.corp.imagePullSecretName=pull
check "OpenShift has no fixed user, the SCC assigns it" \
    '.securityContext == {"fsGroup": null, "runAsGroup": null, "runAsUser": null}' "${work}/osc-values.yaml"
check "the mirror and pull secret are set" \
    '.global.imageRegistry == "mirror.example.com" and .tempo.pullSecrets == ["pull"]' "${work}/osc-values.yaml"
yq 'select(.kind == "StatefulSet") | .spec.template.spec' "${work}/osc-upstream.yaml" >"${work}/osc-pod.yaml"
check "the upstream StatefulSet pulls from the mirror with the pull secret, and has no fixed user" \
    "(.containers[0].image == \"mirror.example.com/grafana/tempo:${version}\") and .imagePullSecrets == [{\"name\": \"pull\"}] and ((.securityContext // {}) | has(\"runAsUser\") | not)" \
    "${work}/osc-pod.yaml"

if helm template tempo "${CHART}" --set goMemLimitPercentage=101 >/dev/null 2>&1; then
    fail "goMemLimitPercentage 101 renders, it should be refused"
else
    echo "ok: goMemLimitPercentage above 100 is refused"
fi

echo "--- the upstream chart with the HelmRelease's values"
yq 'select(.kind == "Service" and .metadata.name == "tempo") | .spec' "${work}/default-upstream.yaml" >"${work}/service.yaml"
check "the tempo Service has the OTLP/HTTP port, 4318, and the query port, 3200" \
    '[.ports[].port] | (index(4318) != null) and (index(3200) != null)' "${work}/service.yaml"
yq 'select(.kind == "StatefulSet") | .spec' "${work}/default-upstream.yaml" >"${work}/sts.yaml"
check "the StatefulSet runs grafana/tempo at the chart's appVersion, with GOMEMLIMIT and a 10Gi volume" \
    "(.template.spec.containers[0].image == \"docker.io/grafana/tempo:${version}\") and ([.template.spec.containers[0].env[] | select(.name == \"GOMEMLIMIT\")] | length == 1) and .volumeClaimTemplates[0].spec.resources.requests.storage == \"10Gi\"" \
    "${work}/sts.yaml"

if [[ -z "${KUBECONFORM:-}" ]]; then
    url="https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}"
    tarball="kubeconform-linux-${arch}.tar.gz"
    mkdir -p "${work}/kubeconform"
    curl -sSfL -o "${work}/kubeconform/${tarball}" "${url}/${tarball}"
    (cd "${work}/kubeconform" && curl -sSfL "${url}/CHECKSUMS" | grep "  ${tarball}\$" | sha256sum -c --quiet -)
    tar -xzf "${work}/kubeconform/${tarball}" -C "${work}/kubeconform" kubeconform
    KUBECONFORM="${work}/kubeconform/kubeconform"
fi
for name in default set osc; do
    "${KUBECONFORM}" -strict -summary "${work}/${name}-upstream.yaml" || fail "kubeconform the upstream chart's ${name} resources"
done

echo "--- run Tempo with the rendered config"
if [[ -z "${TEMPO:-}" ]]; then
    url="https://github.com/grafana/tempo/releases/download/v${version}"
    tarball="tempo_${version}_linux_${arch}.tar.gz"
    mkdir -p "${work}/tempo-release"
    curl -sSfL -o "${work}/tempo-release/${tarball}" "${url}/${tarball}"
    (cd "${work}/tempo-release" && curl -sSfL "${url}/SHA256SUMS" | grep "  ${tarball}\$" | sha256sum -c --quiet -)
    tar -xzf "${work}/tempo-release/${tarball}" -C "${work}/tempo-release" tempo
    TEMPO="${work}/tempo-release/tempo"
fi

# run_tempo <name>: runs Tempo with the config the upstream chart renders from <name>'s values, pushes a trace with
# OTLP/HTTP and reads it back by its ID
function run_tempo() {
    local name="$1" dir="${work}/run-$1" http=13200 otlp=14318
    mkdir -p "${dir}"
    yq 'select(.kind == "ConfigMap" and .metadata.name == "tempo") | .data["tempo.yaml"]' \
        "${work}/${name}-upstream.yaml" >"${dir}/tempo.yaml"
    yq 'select(.kind == "ConfigMap" and .metadata.name == "tempo") | .data["overrides.yaml"]' \
        "${work}/${name}-upstream.yaml" >"${dir}/overrides.yaml"
    # The pod's volumes are directories here, and the ports are free ones, so a local Tempo doesn't clash
    sed -e "s|/var/tempo|${dir}/var|g" -e "s|/tmp/tempo|${dir}/tmp|g" -e "s|/conf/overrides.yaml|${dir}/overrides.yaml|g" \
        "${dir}/tempo.yaml" >"${dir}/tempo-local.yaml"
    yq -i ".server.http_listen_port = ${http} | .server.grpc_listen_port = 19096 |
        .distributor.receivers.otlp.protocols.http.endpoint = \"127.0.0.1:${otlp}\" |
        .distributor.receivers.otlp.protocols.grpc.endpoint = \"127.0.0.1:14317\" |
        .memberlist.bind_port = 17946" "${dir}/tempo-local.yaml"
    # Paths that default to /var/tempo, the pod's volume, and aren't in the rendered config
    D="${dir}/var" yq -i '.backend_scheduler.local_work_path = env(D) + "/backend-scheduler" |
        .live_store.wal.path = env(D) + "/live-store/traces" |
        .live_store.shutdown_marker_dir = env(D) + "/live-store/shutdown-marker" |
        .block_builder.wal.path = env(D) + "/block-builder/traces"' "${dir}/tempo-local.yaml"
    "${TEMPO}" -config.file="${dir}/tempo-local.yaml" >"${dir}/tempo.log" 2>&1 &
    tempo_pid=$!
    local ready=""
    for _ in $(seq 1 60); do
        if [[ "$(curl -s "http://127.0.0.1:${http}/ready" || true)" == "ready" ]]; then ready=true; break; fi
        if ! kill -0 "${tempo_pid}" 2>/dev/null; then break; fi
        sleep 2
    done
    if [[ -z "${ready}" ]]; then
        fail "${name}: Tempo isn't ready with the rendered config"
        tail -30 "${dir}/tempo.log" >&2
    else
        echo "ok: ${name}: Tempo is ready with the rendered config"
        local trace_id span_id now code found=""
        trace_id="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
        span_id="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
        now="$(date +%s)"
        cat >"${dir}/trace.json" <<EOF
{"resourceSpans":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"ci-voters-api"}},
 {"key":"k8s.cluster.name","value":{"stringValue":"ci"}}]},
 "scopeSpans":[{"spans":[{"traceId":"${trace_id}","spanId":"${span_id}","name":"POST /votes","kind":2,
 "startTimeUnixNano":"$((now - 1))000000000","endTimeUnixNano":"${now}000000000"}]}]}]}
EOF
        code="$(curl -s -o "${dir}/push.out" -w '%{http_code}' -H 'Content-Type: application/json' \
            --data @"${dir}/trace.json" "http://127.0.0.1:${otlp}/v1/traces")"
        if [[ "${code}" == "200" ]]; then echo "ok: ${name}: an OTLP/HTTP trace push is accepted"; else fail "${name}: OTLP push returned ${code}: $(cat "${dir}/push.out")"; fi
        for _ in $(seq 1 20); do
            if curl -sf "http://127.0.0.1:${http}/api/v2/traces/${trace_id}" >"${dir}/trace.out" 2>/dev/null &&
                [[ "$(jq -r '[.. | objects | select(.key? == "service.name") | .value.stringValue] | first // empty' "${dir}/trace.out")" == "ci-voters-api" ]]; then
                found=true
                break
            fi
            sleep 1
        done
        if [[ -n "${found}" ]]; then
            echo "ok: ${name}: the trace is returned by its ID, with its service.name"
        else
            fail "${name}: the trace ${trace_id} isn't returned by /api/v2/traces"
            tail -30 "${dir}/tempo.log" >&2
        fi
    fi
    kill "${tempo_pid}" 2>/dev/null || true
    wait "${tempo_pid}" 2>/dev/null || true
    tempo_pid=""
}
run_tempo default
run_tempo set

if ((failures > 0)); then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "The tempo chart checks passed"
