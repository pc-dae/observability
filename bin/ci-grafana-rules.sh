#!/usr/bin/env bash

# Checks the grafana chart's alerting.rules, the Grafana-managed Kubernetes alert rules, for CI, see bin/ci-grafana.sh,
# which runs it:
# - helm template with alerting.rules off and on: the default render has no rules, the rules.yaml provisioning file's
#   structure, unique uids Grafana accepts, every query on the default data source, VictoriaMetrics or Mimir, or on
#   alerting.rules.datasource, and every query but absent()'s keeping the cluster label
# - that rendering fails for invalid alerting.rules values
# - promtool parses every rule's PromQL, and its annotations' templates, as a Prometheus rule file
# - end to end: renders the upstream grafana chart, runs Grafana GRAFANA_VERSION, the chart's appVersion, with its
#   rules.yaml and a VictoriaMetrics data source, VictoriaMetrics VM_VERSION, with sample kube-state-metrics and kubelet
#   series for two clusters, and checks through Grafana's API that the rules load and evaluate without error, that
#   each fires for the series it should, with the cluster label and the annotations rendered, and for no others
# Needs helm, yq, jq, curl and python3. Downloads promtool, Grafana and VictoriaMetrics from their projects' releases,
# checking their checksums.
# Usage: bin/ci-grafana-rules.sh, KEEP_WORK=1 keeps its work directory, with Grafana's and VictoriaMetrics' logs
# Version: 1.0

set -euo pipefail

PROMETHEUS_VERSION="${PROMETHEUS_VERSION:-3.17.0}"
VM_VERSION="${VM_VERSION:-v1.158.0}"

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHART="${ROOT_DIR}/grafana/grafana"
GRAFANA_VERSION="${GRAFANA_VERSION:-$(yq '.appVersion' "${CHART}/Chart.yaml")}"
RULES_FILE="${CHART}/files/kubernetes-alert-rules.yaml"

work="$(mktemp -d)"
pids=()
function cleanup() {
    for pid in "${pids[@]}"; do kill "${pid}" 2>/dev/null || true; done
    wait 2>/dev/null || true
    if [[ -n "${KEEP_WORK:-}" ]]; then
        echo "Kept the work directory ${work}" >&2
    else
        rm -rf "${work}"
    fi
}
trap cleanup EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# check <description> <jq expression that is true> <YAML file>
function check() {
    if ! yq -o json "$3" | jq -e "$2" >/dev/null; then
        fail "$1: $2"
    fi
}

# render <output file> <helm arguments>...: the HelmRelease's values, the upstream chart's
function render() {
    local out="$1"
    shift
    if helm template grafana "${CHART}" "$@" >"${work}/all.yaml"; then
        yq 'select(.kind == "HelmRelease") | .spec.values' "${work}/all.yaml" >"${out}"
    else
        fail "helm template $*"
        echo '{}' >"${out}"
    fi
}

case "$(uname -m)" in
x86_64) arch=amd64 ;;
aarch64 | arm64) arch=arm64 ;;
*) echo "unsupported architecture $(uname -m)" >&2 && exit 1 ;;
esac

rule_names="$(yq -o json '[.rules[].name]' "${RULES_FILE}")"
rule_count="$(jq length <<<"${rule_names}")"
rules='(.alerting."rules.yaml")'
group="(${rules}.groups[0])"

helm dependency build "${CHART}" >/dev/null

echo "--- alerting.rules off"
render "${work}/off.yaml"
check "no rules when off" "${rules} == null" "${work}/off.yaml"

echo "--- alerting.rules on"
render "${work}/on.yaml" --set alerting.rules.enabled=true
v="${work}/on.yaml"
check "apiVersion 1 and one group" "${rules}.apiVersion == 1 and (${rules}.groups | length) == 1" "${v}"
check "group settings" "${group}.name == \"kubernetes\" and ${group}.folder == \"Kubernetes\" and ${group}.interval == \"1m\" and ${group}.orgId == 1" "${v}"
check "every rule in files/kubernetes-alert-rules.yaml" "[${group}.rules[].title] == ${rule_names}" "${v}"
check "unique uids" "[${group}.rules[].uid] | length == (unique | length)" "${v}"
check "uids Grafana accepts" "all(${group}.rules[].uid; test(\"^[a-zA-Z0-9_-]{1,40}\$\"))" "${v}"
check "rules query the default data source, victoriametrics" "all(${group}.rules[]; .data[0].datasourceUid == \"victoriametrics\" and .data[0].model.datasource.uid == \"victoriametrics\")" "${v}"
check "condition C, a threshold on B, a math expression on A" "all(${group}.rules[]; .condition == \"C\" and [.data[].refId] == [\"A\", \"B\", \"C\"] and .data[1].model.type == \"math\" and .data[2].model.type == \"threshold\")" "${v}"
check "instant queries" "all(${group}.rules[]; .data[0].model.instant == true)" "${v}"
check "for, severity, summary, description and runbook_url" "all(${group}.rules[]; (.for | test(\"^[0-9]+[smh]\$\")) and (.labels.severity | IN(\"critical\", \"warning\")) and .annotations.summary != \"\" and .annotations.description != \"\" and (.annotations.runbook_url | startswith(\"https://\")))" "${v}"
check "No data is OK and errors alert" "all(${group}.rules[]; .noDataState == \"OK\" and .execErrState == \"Error\")" "${v}"
check "no contact point" "all(${group}.rules[]; .notification_settings == null)" "${v}"
check "every query but absent()'s keeps cluster" "all(${group}.rules[] | select(.title != \"KubernetesMetricsAbsent\"); .data[0].model.expr | test(\"by \\\\([^)]*cluster\"))" "${v}"
check "annotations escaped for tpl, \$ isn't, Grafana reads annotations raw" "${group}.rules[0].annotations.description | contains(\"{{\\\"{{\\\"}} \$labels.container }}\")" "${v}"
check "the math expression, which Grafana reads raw" "${group}.rules[0].data[1].model.expression == \"is_number(\$A) || is_nan(\$A) || is_inf(\$A)\"" "${v}"
check "mixin runbooks" "${group}.rules[0].annotations.runbook_url == \"https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubepodcrashlooping\"" "${v}"

echo "--- alerting.rules with Mimir"
render "${work}/mimir.yaml" --set alerting.rules.enabled=true --set datasources.mimir.enabled=true --set datasources.default=mimir
check "rules query the default data source, mimir" "all(${group}.rules[]; .data[0].datasourceUid == \"mimir\")" "${work}/mimir.yaml"
render "${work}/both.yaml" --set alerting.rules.enabled=true --set datasources.mimir.enabled=true --set alerting.rules.datasource=mimir
check "rules query alerting.rules.datasource" "all(${group}.rules[]; .data[0].datasourceUid == \"mimir\")" "${work}/both.yaml"
check "the default data source is unchanged" '[.datasources."datasources.yaml".datasources[] | select(.isDefault) | .uid] == ["victoriametrics"]' "${work}/both.yaml"

echo "--- alerting.rules settings"
render "${work}/settings.yaml" --set alerting.rules.enabled=true --set 'alerting.rules.disabled={KubeJobFailed,KubeNodeNotReady}' \
    --set alerting.rules.labels.team=platform --set alerting.rules.interval=30s --set alerting.rules.folder=Alerts
check "disabled rules left out" "(${group}.rules | length) == (${rule_count} - 2) and ([${group}.rules[].title] | index(\"KubeJobFailed\") == null)" "${work}/settings.yaml"
check "extra labels" "all(${group}.rules[]; .labels.team == \"platform\" and .labels.severity != null)" "${work}/settings.yaml"
check "interval and folder" "${group}.interval == \"30s\" and ${group}.folder == \"Alerts\"" "${work}/settings.yaml"

echo "--- alerting.rules with alerting.github"
render "${work}/github.yaml" --set alerting.rules.enabled=true --set alerting.github.enabled=true \
    --set alerting.github.repositories[0].name=voters --set alerting.github.repositories[0].repository=o/r
check "rules, contact points and policies" '.alerting | has("rules.yaml") and has("contactpoints.yaml") and has("policies.yaml")' "${work}/github.yaml"

echo "--- invalid alerting.rules values fail"
# expect_failure <description> <message the failure must contain> <helm --set arguments>...
function expect_failure() {
    local description="$1" message="$2"
    shift 2
    if helm template grafana "${CHART}" --set alerting.rules.enabled=true "$@" >/dev/null 2>"${work}/error"; then
        fail "${description}: rendering didn't fail"
    elif ! grep -qF "${message}" "${work}/error"; then
        fail "${description}: wrong error: $(cat "${work}/error")"
    fi
}
expect_failure "a disabled data source" "alerting.rules.datasource is mimir, which is not a provisioned data source" \
    --set alerting.rules.datasource=mimir
expect_failure "a Loki data source" "alerting.rules.datasource is loki, a loki data source" --set alerting.rules.datasource=loki
expect_failure "an unknown rule disabled" "alerting.rules.disabled has KubeNope" --set 'alerting.rules.disabled={KubeNope}'
expect_failure "an invalid noDataState" "alerting.rules.noDataState must be" --set alerting.rules.noDataState=Firing
expect_failure "upstream rules set too" "grafana.alerting.rules.yaml is set" --set 'grafana.alerting.rules\.yaml.apiVersion=1'

echo "--- promtool parses the rules"
curl -sSfL -o "${work}/prometheus.tar.gz" \
    "https://github.com/prometheus/prometheus/releases/download/v${PROMETHEUS_VERSION}/prometheus-${PROMETHEUS_VERSION}.linux-${arch}.tar.gz"
curl -sSfL -o "${work}/prometheus.sha256" \
    "https://github.com/prometheus/prometheus/releases/download/v${PROMETHEUS_VERSION}/sha256sums.txt"
(cd "${work}" && grep " prometheus-${PROMETHEUS_VERSION}.linux-${arch}.tar.gz\$" prometheus.sha256 |
    sed "s/ prometheus-.*/ prometheus.tar.gz/" | sha256sum -c --quiet)
tar -xzf "${work}/prometheus.tar.gz" -C "${work}" --strip-components=1 "prometheus-${PROMETHEUS_VERSION}.linux-${arch}/promtool"
yq '{"groups": [{"name": "kubernetes", "rules": [.rules[] | {"alert": .name, "expr": .expr, "for": .for,
    "labels": {"severity": .severity}, "annotations": {"summary": .summary, "description": .description}}]}]}' \
    "${RULES_FILE}" >"${work}/prometheus-rules.yaml"
"${work}/promtool" check rules "${work}/prometheus-rules.yaml" || fail "promtool check rules"

echo "--- Grafana ${GRAFANA_VERSION} evaluates the rules on VictoriaMetrics ${VM_VERSION}"
# The upstream chart's rules.yaml, after its tpl, evaluated every 10s
render "${work}/e2e.yaml" --set alerting.rules.enabled=true --set alerting.rules.interval=10s
chart="$(yq '.upstream.grafana.chart' "${CHART}/values.yaml")"
version="$(yq '.upstream.grafana.version' "${CHART}/values.yaml")"
repository="$(yq '.upstream.grafana.repository' "${CHART}/values.yaml")"
helm pull "${chart}" --repo "${repository}" --version "${version}" --untar --untardir "${work}/upstream"
helm template grafana "${work}/upstream/${chart}" -f "${work}/e2e.yaml" >"${work}/upstream.yaml" || fail "helm template upstream"
mkdir -p "${work}/provisioning/"{alerting,datasources,dashboards,plugins,notifiers,access-control} "${work}/grafana-data"
yq 'select(.kind == "ConfigMap" and .metadata.name == "grafana") | .data["rules.yaml"]' \
    "${work}/upstream.yaml" >"${work}/provisioning/alerting/rules.yaml"
check "the upstream chart renders rules.yaml" ".groups[0].rules | length == ${rule_count}" "${work}/provisioning/alerting/rules.yaml"

curl -sSfL -o "${work}/vm.tar.gz" \
    "https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/${VM_VERSION}/victoria-metrics-linux-${arch}-${VM_VERSION}.tar.gz"
curl -sSfL -o "${work}/vm.sha256" \
    "https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/${VM_VERSION}/victoria-metrics-linux-${arch}-${VM_VERSION}_checksums.txt"
(cd "${work}" && grep " victoria-metrics-linux-${arch}-${VM_VERSION}.tar.gz\$" vm.sha256 |
    sed "s/ victoria-metrics-.*/ vm.tar.gz/" | sha256sum -c --quiet)
tar -xzf "${work}/vm.tar.gz" -C "${work}" victoria-metrics-prod
curl -sSfL -o "${work}/grafana.tar.gz" "https://dl.grafana.com/oss/release/grafana-${GRAFANA_VERSION}.linux-${arch}.tar.gz"
echo "$(curl -sSfL "https://dl.grafana.com/oss/release/grafana-${GRAFANA_VERSION}.linux-${arch}.tar.gz.sha256")  ${work}/grafana.tar.gz" |
    sha256sum -c --quiet
mkdir -p "${work}/grafana"
tar -xzf "${work}/grafana.tar.gz" -C "${work}/grafana" --strip-components=1

vm_port=18428
grafana_port=13000
"${work}/victoria-metrics-prod" -storageDataPath="${work}/vm-data" -httpListenAddr="127.0.0.1:${vm_port}" \
    -retentionPeriod=1d -search.latencyOffset=0s -search.disableCache >"${work}/vm.log" 2>&1 &
pids+=("$!")
cat >"${work}/provisioning/datasources/datasources.yaml" <<YAML
apiVersion: 1
datasources:
  - name: VictoriaMetrics
    uid: victoriametrics
    type: prometheus
    access: proxy
    url: http://127.0.0.1:${vm_port}
    isDefault: true
YAML
GF_PATHS_HOME="${work}/grafana" GF_PATHS_DATA="${work}/grafana-data" GF_PATHS_LOGS="${work}/grafana-data/log" \
    GF_PATHS_PLUGINS="${work}/grafana-data/plugins" GF_PATHS_PROVISIONING="${work}/provisioning" \
    GF_SERVER_HTTP_ADDR=127.0.0.1 GF_SERVER_HTTP_PORT="${grafana_port}" GF_SECURITY_ADMIN_PASSWORD=ci-only \
    GF_UNIFIED_ALERTING_MIN_INTERVAL=10s GF_ANALYTICS_REPORTING_ENABLED=false GF_ANALYTICS_CHECK_FOR_UPDATES=false \
    GF_PLUGINS_PREINSTALL_DISABLED=true GF_LOG_MODE=console \
    "${work}/grafana/bin/grafana" server --homepath "${work}/grafana" >"${work}/grafana.log" 2>&1 &
pids+=("$!")

# Sample series: for each rule a series it fires for, with cluster test, and series it mustn't fire for. The gone
# cluster stopped sending 20 minutes ago. Written every 10s while the test runs, with the history the range functions
# need, so they are current for VictoriaMetrics' instant queries.
python3 -I - "${work}/samples.prom" <<'EOF'
import sys
series = """
kube_pod_container_status_waiting_reason{namespace="apps",pod="crash",container="app",reason="CrashLoopBackOff"} 1
kube_pod_container_status_waiting_reason{namespace="apps",pod="starting",container="app",reason="ContainerCreating"} 1
kube_pod_container_status_waiting_reason{namespace="apps",pod="pull",container="app",reason="ImagePullBackOff"} 1
kube_pod_status_phase{namespace="apps",pod="pending",phase="Pending"} 1
kube_pod_status_phase{namespace="apps",pod="pending",phase="Running"} 0
kube_pod_owner{namespace="apps",pod="pending",owner_kind="ReplicaSet",owner_name="web-1"} 1
kube_pod_status_phase{namespace="apps",pod="job-pod",phase="Pending"} 1
kube_pod_owner{namespace="apps",pod="job-pod",owner_kind="Job",owner_name="batch"} 1
kube_pod_status_phase{namespace="apps",pod="running",phase="Pending"} 0
kube_pod_status_phase{namespace="apps",pod="running",phase="Running"} 1
kube_pod_owner{namespace="apps",pod="running",owner_kind="ReplicaSet",owner_name="web-1"} 1
kube_pod_container_status_last_terminated_reason{namespace="apps",pod="oom",container="app",reason="OOMKilled"} 1
kube_pod_container_status_last_terminated_reason{namespace="apps",pod="error",container="app",reason="Error"} 1
kube_deployment_spec_replicas{namespace="apps",deployment="web"} 3
kube_deployment_status_replicas_available{namespace="apps",deployment="web"} 1
kube_deployment_spec_replicas{namespace="apps",deployment="api"} 2
kube_deployment_status_replicas_available{namespace="apps",deployment="api"} 2
kube_statefulset_replicas{namespace="apps",statefulset="db"} 2
kube_statefulset_status_replicas_ready{namespace="apps",statefulset="db"} 1
kube_statefulset_replicas{namespace="apps",statefulset="cache"} 1
kube_statefulset_status_replicas_ready{namespace="apps",statefulset="cache"} 1
kube_daemonset_status_desired_number_scheduled{namespace="kube-system",daemonset="agent"} 3
kube_daemonset_status_number_ready{namespace="kube-system",daemonset="agent"} 2
kube_daemonset_status_desired_number_scheduled{namespace="kube-system",daemonset="proxy"} 3
kube_daemonset_status_number_ready{namespace="kube-system",daemonset="proxy"} 3
kube_job_failed{namespace="apps",job_name="batch",condition="true"} 1
kube_job_failed{namespace="apps",job_name="batch",condition="false"} 0
kube_job_failed{namespace="apps",job_name="nightly",condition="true"} 0
kube_node_status_condition{node="n1",condition="Ready",status="true"} 1
kube_node_status_condition{node="n2",condition="Ready",status="true"} 0
kube_node_status_condition{node="n2",condition="Ready",status="false"} 1
kube_node_info{node="n1"} 1
kube_node_info{node="n2"} 1
kubelet_volume_stats_available_bytes{namespace="apps",persistentvolumeclaim="full"} 1
kubelet_volume_stats_capacity_bytes{namespace="apps",persistentvolumeclaim="full"} 100
kubelet_volume_stats_available_bytes{namespace="apps",persistentvolumeclaim="roomy"} 50
kubelet_volume_stats_capacity_bytes{namespace="apps",persistentvolumeclaim="roomy"} 100
kubelet_volume_stats_available_bytes{namespace="apps",persistentvolumeclaim="readonly"} 1
kubelet_volume_stats_capacity_bytes{namespace="apps",persistentvolumeclaim="readonly"} 100
kube_persistentvolumeclaim_access_mode{namespace="apps",persistentvolumeclaim="readonly",access_mode="ReadOnlyMany"} 1
kube_persistentvolumeclaim_status_phase{namespace="apps",persistentvolumeclaim="waiting",phase="Pending"} 1
kube_persistentvolumeclaim_status_phase{namespace="apps",persistentvolumeclaim="roomy",phase="Pending"} 0
kube_persistentvolume_status_phase{persistentvolume="pv-broken",phase="Failed"} 1
kube_persistentvolume_status_phase{persistentvolume="pv-ok",phase="Failed"} 0
"""
with open(sys.argv[1], "w") as out:
    for line in series.strip().splitlines():
        name, rest = line.split("{", 1)
        out.write(f'{name}{{cluster="test",job="kube-state-metrics",{rest}\n')
EOF

# push <file> [<offset in seconds>...]: writes the samples at now minus each offset
function push() {
    local file="$1" now ts offset
    shift
    now="$(date +%s)"
    for offset in "$@"; do
        ts=$(((now - offset) * 1000))
        sed "s/\$/ ${ts}/" "${file}"
    done | curl -sSf --data-binary @- "http://127.0.0.1:${vm_port}/api/v1/import/prometheus"
}
for _ in $(seq 1 30); do
    curl -sf "http://127.0.0.1:${vm_port}/health" >/dev/null && break
    sleep 1
done
# History: the OOM killed container's restarts went from 0 to 1 5 minutes ago, the gone cluster stopped 20 minutes ago
printf 'kube_pod_container_status_restarts_total{cluster="test",job="kube-state-metrics",namespace="apps",pod="oom",container="app"} 0\n' >"${work}/oom-before.prom"
printf 'kube_pod_container_status_restarts_total{cluster="test",job="kube-state-metrics",namespace="apps",pod="oom",container="app"} 1\n' >"${work}/oom-after.prom"
printf 'kube_pod_container_status_restarts_total{cluster="test",job="kube-state-metrics",namespace="apps",pod="error",container="app"} 4\n' >"${work}/steady.prom"
printf 'kube_node_info{cluster="gone",job="kube-state-metrics",node="g1"} 1\n' >"${work}/gone.prom"
push "${work}/oom-before.prom" 900 840 780 720 660 600 540 480 420 360
push "${work}/gone.prom" 1800 1740 1680 1620 1560 1500 1440 1380 1320 1260 1200
push "${work}/samples.prom" 600 540 480 420 360 300 240 180 120 60
push "${work}/steady.prom" 600 540 480 420 360 300 240 180 120 60
push "${work}/oom-after.prom" 300 240 180 120 60
(
    while true; do
        push "${work}/samples.prom" 0
        push "${work}/steady.prom" 0
        push "${work}/oom-after.prom" 0
        sleep 10
    done
) &
pids+=("$!")

api="http://127.0.0.1:${grafana_port}"
for _ in $(seq 1 120); do
    curl -sf "${api}/api/health" >/dev/null && break
    sleep 1
done
if ! curl -sf "${api}/api/health" >/dev/null; then
    fail "Grafana didn't start"
    tail -50 "${work}/grafana.log" >&2
fi

# Waits until every rule has evaluated, and the OOM killed rule, whose for is 0s, fires, then checks them
expected='{
  "KubePodCrashLooping": [{"namespace": "apps", "pod": "crash", "container": "app"}],
  "KubePodNotReady": [{"namespace": "apps", "pod": "pending", "owner_kind": "ReplicaSet"}],
  "KubeContainerImagePullFailing": [{"namespace": "apps", "pod": "pull", "reason": "ImagePullBackOff"}],
  "KubeContainerOOMKilled": [{"namespace": "apps", "pod": "oom", "container": "app"}],
  "KubeDeploymentReplicasMismatch": [{"namespace": "apps", "deployment": "web"}],
  "KubeStatefulSetReplicasMismatch": [{"namespace": "apps", "statefulset": "db"}],
  "KubeDaemonSetRolloutStuck": [{"namespace": "kube-system", "daemonset": "agent"}],
  "KubeJobFailed": [{"namespace": "apps", "job_name": "batch"}],
  "KubeNodeNotReady": [{"node": "n2"}],
  "KubePersistentVolumeFillingUp": [{"namespace": "apps", "persistentvolumeclaim": "full"}],
  "KubePersistentVolumeClaimPending": [{"namespace": "apps", "persistentvolumeclaim": "waiting"}],
  "KubePersistentVolumeErrors": [{"persistentvolume": "pv-broken", "phase": "Failed"}],
  "KubernetesMetricsMissing": [{"cluster": "gone"}],
  "KubernetesMetricsAbsent": []
}'
check "the end to end test covers every rule" "(${expected} | keys) == (${rule_names} | sort)" "${RULES_FILE}"
rules_json="${work}/rules.json"
evaluated=false
for _ in $(seq 1 30); do
    sleep 5
    curl -sf -u admin:ci-only "${api}/api/prometheus/grafana/api/v1/rules" >"${rules_json}" || continue
    if jq -e --argjson n "${rule_count}" \
        '[.data.groups[].rules[] | select(.lastEvaluation | startswith("0001") | not)] | length == $n' "${rules_json}" >/dev/null &&
        jq -e '[.data.groups[].rules[] | select(.name == "KubeContainerOOMKilled") | .alerts[]] | length > 0' "${rules_json}" >/dev/null; then
        # Once more, so every rule has evaluated with all the samples
        sleep 12
        curl -sf -u admin:ci-only "${api}/api/prometheus/grafana/api/v1/rules" >"${rules_json}" && evaluated=true
        break
    fi
done
if [[ "${evaluated}" != true ]]; then
    fail "Grafana didn't load and evaluate the ${rule_count} rules"
    jq '[.data.groups[]?.rules[]? | {name, health, state, lastEvaluation, lastError}]' "${rules_json}" >&2 || true
    tail -50 "${work}/grafana.log" >&2
else
    rules_json_doc="$(cat "${rules_json}")"
    while IFS= read -r name; do
        rule="$(jq --arg name "${name}" '[.data.groups[].rules[] | select(.name == $name)][0]' <<<"${rules_json_doc}")"
        if [[ "$(jq -r '.health' <<<"${rule}")" != ok ]]; then
            fail "${name}: health $(jq -c '{health, lastError}' <<<"${rule}")"
        fi
        want="$(jq -c --arg name "${name}" '.[$name]' <<<"${expected}")"
        # The alerts pending or firing, Normal ones, e.g. Normal (NoData), are all well
        rule="$(jq '.alerts = [.alerts[] | select(.state | test("^(Pending|Alerting|Firing)"; "i"))]' <<<"${rule}")"
        # Their identifying labels, those in the expectation
        got="$(jq -cS --argjson want "${want}" '[.alerts[] | .labels as $l |
            ($want[0] // {} | keys) as $keys | reduce $keys[] as $k ({}; .[$k] = $l[$k])] | sort' <<<"${rule}")"
        if [[ "${got}" != "$(jq -cS 'sort' <<<"${want}")" ]]; then
            fail "${name}: alerts for $(jq -c '[.alerts[].labels]' <<<"${rule}"), wanted ${want}"
            continue
        fi
        if [[ "$(jq length <<<"${want}")" -gt 0 ]]; then
            want_cluster="$(jq -r '.[0].cluster // "test"' <<<"${want}")"
            jq -e --arg c "${want_cluster}" 'all(.alerts[]; .labels.cluster == $c)' <<<"${rule}" >/dev/null ||
                fail "${name}: alerts without cluster ${want_cluster}: $(jq -c '[.alerts[] | {labels, state}]' <<<"${rule}")"
            jq -e 'all(.alerts[]; (.annotations.description | test("[{}$]") | not) and (.annotations.runbook_url | startswith("https://")))' <<<"${rule}" >/dev/null ||
                fail "${name}: annotations not rendered: $(jq -c '[.alerts[].annotations]' <<<"${rule}")"
        fi
    done < <(jq -r '.[]' <<<"${rule_names}")
    jq -e '[.data.groups[].rules[] | select(.name == "KubePodCrashLooping") | .alerts[0].annotations.description][0] |
        contains("Container app of pod apps/crash in cluster test")' "${rules_json}" >/dev/null ||
        fail "KubePodCrashLooping's description isn't rendered with its labels"
fi

if ((failures > 0)); then
    echo "${failures} alerting.rules checks failed" >&2
    exit 1
fi
echo "alerting.rules checks passed"
