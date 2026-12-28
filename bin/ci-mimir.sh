#!/usr/bin/env bash

# Checks the mimir chart, for CI, see .github/workflows/ci.yaml:
# - it lints and renders in both modes, distributed, the default, a Flux HelmRelease of the upstream chart, and
#   monolithic, the chart's own StatefulSet, Service and Ingress, and refuses another mode
# - the monolithic resources pass kubeconform, the Service is mimir-gateway on port 80, as in distributed mode, the
#   Ingress uses mimir-distributed.gateway.ingress and sends every path to it, osc renders the Route and no Ingress,
#   OpenShift gets no fixed user, the corporate mirror and pull secret are used, GOMEMLIMIT is a percentage of the
#   memory limit, and the StatefulSet's persistentVolumeClaimRetentionPolicy is only set when
#   monolithic.storage.persistentVolumeClaimRetentionPolicy is
# - Mimir runs with the rendered monolithic config, the chart's appVersion from its release, accepts an OTLP push,
#   names the metric as the otel gateway's VictoriaMetrics exporter does, and answers a PromQL query for it
# Needs helm, yq, jq and curl. Downloads kubeconform KUBECONFORM_VERSION unless KUBECONFORM is set to its path, and
# Mimir, checked against its release's checksum, unless MIMIR is set to its path.
# Usage: bin/ci-mimir.sh
# Version: 1.1

set -euo pipefail

KUBECONFORM_VERSION="${KUBECONFORM_VERSION:-v0.8.0}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART="${ROOT}/mimir/mimir"

work="$(mktemp -d)"
mimir_pid=""
function cleanup() {
    if [[ -n "${mimir_pid}" ]]; then kill "${mimir_pid}" 2>/dev/null || true; fi
    rm -rf "${work}"
}
trap cleanup EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# check <description> <jq expression, true when the check passes, on the array of the YAML file's documents> <file>
function check() {
    if [[ "$(yq ea -o json -I0 '[.]' "$3" | jq -r "$2")" == "true" ]]; then
        echo "ok: $1"
    else
        fail "$1"
    fi
}

case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64 | arm64) arch=arm64 ;; *) arch="$(uname -m)" ;; esac

helm dependency build "${CHART}" >/dev/null
helm lint "${CHART}"
helm lint "${CHART}" --set mode=monolithic

ingress=(--set mimir-distributed.gateway.ingress.enabled=true
    --set 'mimir-distributed.gateway.ingress.ingressClassName=nginx'
    --set 'mimir-distributed.gateway.ingress.hosts[0].host=mimir.example.com'
    --set 'mimir-distributed.gateway.ingress.hosts[0].paths[0].path=/'
    --set 'mimir-distributed.gateway.ingress.tls[0].secretName=mimir-tls'
    --set 'mimir-distributed.gateway.ingress.tls[0].hosts[0]=mimir.example.com')

echo "--- distributed mode, the default"
helm template t "${CHART}" -n mimir --set clusterType=eks >"${work}/distributed.yaml"
check "a HelmRelease of the upstream chart" '[.[] | select(.kind == "HelmRelease")] | length == 1' "${work}/distributed.yaml"
check "no StatefulSet of its own" '[.[] | select(.kind == "StatefulSet")] | length == 0' "${work}/distributed.yaml"

echo "--- monolithic mode"
helm template t "${CHART}" -n mimir --set mode=monolithic --set clusterType=k8s "${ingress[@]}" >"${work}/mono.yaml"
check "no HelmRelease" '[.[] | select(.kind == "HelmRelease" or .kind == "HelmRepository")] | length == 0' "${work}/mono.yaml"
check "one StatefulSet replica" '[.[] | select(.kind == "StatefulSet") | .spec.replicas] == [1]' "${work}/mono.yaml"
check "the mimir-gateway Service on port 80, as in distributed mode" \
    '[.[] | select(.kind == "Service" and .metadata.name == "mimir-gateway") | .spec.ports[] | select(.port == 80 and .targetPort == "http-metrics")] | length == 1' \
    "${work}/mono.yaml"
check "the image is grafana/mimir at the chart's appVersion" \
    "[.[] | select(.kind == \"StatefulSet\") | .spec.template.spec.containers[0].image] == [\"docker.io/grafana/mimir:$(yq -r .appVersion "${CHART}/Chart.yaml")\"]" \
    "${work}/mono.yaml"
check "the pods have the app.kubernetes.io/name: mimir label otel-cluster's backends select" \
    '[.[] | select(.kind == "StatefulSet") | .spec.template.metadata.labels["app.kubernetes.io/name"]] == ["mimir"]' "${work}/mono.yaml"
check "the pods run as user 10001 on Kubernetes" \
    '[.[] | select(.kind == "StatefulSet") | .spec.template.spec.securityContext.runAsUser] == [10001]' "${work}/mono.yaml"
check "GOMEMLIMIT is 85% of the 2Gi limit" \
    '[.[] | select(.kind == "StatefulSet") | .spec.template.spec.containers[0].env[] | select(.name == "GOMEMLIMIT") | .value] == ["1740MiB"]' \
    "${work}/mono.yaml"
check "the Ingress sends mimir.example.com/ to mimir-gateway" \
    '[.[] | select(.kind == "Ingress") | .spec.rules[] | select(.host == "mimir.example.com") | .http.paths[] | select(.path == "/" and .pathType == "Prefix" and .backend.service.name == "mimir-gateway")] | length == 1' \
    "${work}/mono.yaml"
check "no persistentVolumeClaimRetentionPolicy by default, Kubernetes' Retain" \
    '[.[] | select(.kind == "StatefulSet") | .spec | has("persistentVolumeClaimRetentionPolicy")] == [false]' "${work}/mono.yaml"
check "the Ingress has the TLS secret" '[.[] | select(.kind == "Ingress") | .spec.tls[0].secretName] == ["mimir-tls"]' "${work}/mono.yaml"
yq 'select(.kind == "ConfigMap" and .metadata.name == "mimir-config") | .data["mimir.yaml"]' "${work}/mono.yaml" >"${work}/mimir.yaml"
check "the limits and retention are those of distributed mode" \
    '.[0] | .limits.otel_metric_suffixes_enabled == true and .limits.compactor_blocks_retention_period == "14d" and .multitenancy_enabled == false' \
    "${work}/mimir.yaml"

helm template t "${CHART}" -n mimir --set mode=monolithic --set clusterType=k8s --set retention.period=30d \
    --set monolithic.structuredConfig.server.log_level=debug --set monolithic.goMemLimitPercentage=0 \
    --set monolithic.resources.limits.memory=3Gi \
    --set monolithic.storage.persistentVolumeClaimRetentionPolicy.whenDeleted=Delete >"${work}/mono-set.yaml"
yq 'select(.kind == "ConfigMap") | .data["mimir.yaml"]' "${work}/mono-set.yaml" >"${work}/mimir-set.yaml"
check "retention.period and monolithic.structuredConfig are used" \
    '.[0] | .limits.compactor_blocks_retention_period == "30d" and .server.log_level == "debug" and .server.http_listen_port == 8080' \
    "${work}/mimir-set.yaml"
check "monolithic.storage.persistentVolumeClaimRetentionPolicy is the StatefulSet's" \
    '[.[] | select(.kind == "StatefulSet") | .spec.persistentVolumeClaimRetentionPolicy] == [{"whenDeleted": "Delete"}]' \
    "${work}/mono-set.yaml"
check "goMemLimitPercentage 0 sets no GOMEMLIMIT" \
    '[.[] | select(.kind == "StatefulSet") | .spec.template.spec.containers[0].env[] | select(.name == "GOMEMLIMIT")] | length == 0' \
    "${work}/mono-set.yaml"

helm template t "${CHART}" -n mimir --set mode=monolithic --set clusterType=osc "${ingress[@]}" \
    --set global.corp.mirrorRegistry=mirror.example.com --set global.corp.imagePullSecretName=pull >"${work}/mono-osc.yaml"
check "osc renders the Route to mimir-gateway and no Ingress" \
    '([.[] | select(.kind == "Route") | .spec.to.name] == ["mimir-gateway"]) and ([.[] | select(.kind == "Ingress")] | length == 0)' \
    "${work}/mono-osc.yaml"
check "OpenShift has no fixed user, the SCC assigns it" \
    '[.[] | select(.kind == "StatefulSet") | .spec.template.spec.securityContext] == [null]' "${work}/mono-osc.yaml"
check "the image is from the mirror, with the pull secret" \
    '[.[] | select(.kind == "StatefulSet") | .spec.template.spec | ((.containers[0].image | test("^mirror.example.com/grafana/mimir:")) and .imagePullSecrets[0].name == "pull")] == [true]' \
    "${work}/mono-osc.yaml"

if helm template t "${CHART}" --set mode=single >/dev/null 2>&1; then
    fail "mode single renders, it should be refused"
else
    echo "ok: another mode is refused"
fi

echo "--- kubeconform the monolithic resources"
if [[ -z "${KUBECONFORM:-}" ]]; then
    url="https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}"
    tarball="kubeconform-linux-${arch}.tar.gz"
    mkdir -p "${work}/kubeconform"
    curl -sSfL -o "${work}/kubeconform/${tarball}" "${url}/${tarball}"
    (cd "${work}/kubeconform" && curl -sSfL "${url}/CHECKSUMS" | grep "  ${tarball}\$" | sha256sum -c --quiet -)
    tar -xzf "${work}/kubeconform/${tarball}" -C "${work}/kubeconform" kubeconform
    KUBECONFORM="${work}/kubeconform/kubeconform"
fi
"${KUBECONFORM}" -strict -summary "${work}/mono.yaml" "${work}/mono-set.yaml" || fail "kubeconform the monolithic resources"

echo "--- run Mimir with the rendered monolithic config"
if [[ -z "${MIMIR:-}" ]]; then
    version="$(yq -r .appVersion "${CHART}/Chart.yaml")"
    url="https://github.com/grafana/mimir/releases/download/mimir-${version}"
    curl -sSfL -o "${work}/mimir-bin" "${url}/mimir-linux-${arch}"
    echo "$(curl -sSfL "${url}/mimir-linux-${arch}-sha-256" | tr -d '[:space:]')  ${work}/mimir-bin" | sha256sum -c --quiet -
    chmod +x "${work}/mimir-bin"
    MIMIR="${work}/mimir-bin"
fi
# The pod's /data volume is a directory here, and the ports are free ones, so a local Mimir doesn't clash
port=18080
sed -e "s|/data/|${work}/data/|g" "${work}/mimir.yaml" >"${work}/mimir-local.yaml"
yq -i ".server.http_listen_port = ${port} | .server.grpc_listen_port = 19095" "${work}/mimir-local.yaml"
mkdir -p "${work}/data"
POD_IP=127.0.0.1 "${MIMIR}" -config.file="${work}/mimir-local.yaml" -config.expand-env=true >"${work}/mimir.log" 2>&1 &
mimir_pid=$!
ready=""
for _ in $(seq 1 60); do
    if [[ "$(curl -s "http://127.0.0.1:${port}/ready" || true)" == "ready" ]]; then ready=true; break; fi
    if ! kill -0 "${mimir_pid}" 2>/dev/null; then break; fi
    sleep 2
done
if [[ -z "${ready}" ]]; then
    fail "Mimir isn't ready with the rendered config"
    tail -30 "${work}/mimir.log" >&2
else
    echo "ok: Mimir is ready with the rendered config"
    now="$(date +%s)000000000"
    cat >"${work}/otlp.json" <<EOF
{"resourceMetrics":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"ci"}}]},
 "scopeMetrics":[{"metrics":[{"name":"ci_test_requests","unit":"1","sum":{"aggregationTemporality":2,"isMonotonic":true,
 "dataPoints":[{"asInt":"42","timeUnixNano":"${now}","attributes":[{"key":"cluster","value":{"stringValue":"kind"}}]}]}}]}]}]}
EOF
    code="$(curl -s -o "${work}/push.out" -w '%{http_code}' -H 'Content-Type: application/json' \
        --data @"${work}/otlp.json" "http://127.0.0.1:${port}/otlp/v1/metrics")"
    if [[ "${code}" == "200" ]]; then echo "ok: an OTLP push is accepted"; else fail "OTLP push returned ${code}: $(cat "${work}/push.out")"; fi
    value=""
    for _ in $(seq 1 10); do
        value="$(curl -s "http://127.0.0.1:${port}/prometheus/api/v1/query" --data-urlencode 'query=ci_test_requests_total{cluster="kind"}' |
            jq -r '.data.result[0].value[1] // empty')"
        [[ -n "${value}" ]] && break
        sleep 1
    done
    if [[ "${value}" == "42" ]]; then
        echo "ok: PromQL returns ci_test_requests_total, with the _total suffix the remote write exporter adds"
    else
        fail "PromQL for ci_test_requests_total returned '${value}'"
        tail -30 "${work}/mimir.log" >&2
    fi
fi

if ((failures > 0)); then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "The mimir chart checks passed"
