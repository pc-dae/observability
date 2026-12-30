#!/usr/bin/env bash

# Checks the grafana chart's alerting.rules, the Grafana-managed Kubernetes alert rules, for CI, see bin/ci-grafana.sh,
# which runs it:
# - helm template with alerting.rules off and on: the default render has no rules, the rules.yaml provisioning file's
#   structure, unique uids Grafana accepts, every metrics query on the default data source, VictoriaMetrics or Mimir,
#   or on alerting.rules.datasource, every logs query on Loki, alerting.rules.logsDatasource, and every query but
#   absent()'s keeping the cluster label
# - that rendering fails for invalid alerting.rules values
# - every provisioned Prometheus and Loki data source has manageAlerts false, so Grafana doesn't probe for a ruler
# - promtool parses every metrics rule's PromQL, and its annotations' templates, as a Prometheus rule file
# - grafana/rules-template-test expands every annotation of the rules.yaml the upstream chart renders as Grafana does,
#   with a value, with NaN and with no values, e.g. after Grafana restarts, without an error or a [no value]
# - end to end: renders the upstream grafana chart, runs Grafana GRAFANA_VERSION, the chart's appVersion, with its
#   rules.yaml, a VictoriaMetrics data source, VictoriaMetrics VM_VERSION, with sample kube-state-metrics, cadvisor,
#   kubelet and node-exporter series for two clusters, and a Loki data source, Loki LOKI_VERSION, the loki chart's
#   appVersion, with sample pod logs sent with OTLP, and checks through Grafana's API that the rules load and evaluate
#   without error, that each fires for the series it should, with the cluster label and the annotations rendered, and
#   for no others, that Grafana logs no error expanding them, that FluxReconciliationFailure stays firing while a
#   HelmRelease's Ready switches between False and Unknown as it retries, and resolves once it is True, that
#   ExternalSecretNotReady fires for ExternalSecrets and PushSecrets whose Ready is False, with their reason, and that the
#   Kubernetes / Logs dashboard's panels select the lines of the levels its Level variable selects
# Needs helm, yq, jq, curl, Go and python3. Downloads promtool, Grafana, VictoriaMetrics and Loki from their
# projects' releases, checking their checksums.
# Usage: bin/ci-grafana-rules.sh, KEEP_WORK=1 keeps its work directory, with Grafana's and VictoriaMetrics' logs
# Version: 1.3

set -euo pipefail

PROMETHEUS_VERSION="${PROMETHEUS_VERSION:-3.17.0}"
VM_VERSION="${VM_VERSION:-v1.158.0}"

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHART="${ROOT_DIR}/grafana/grafana"
GRAFANA_VERSION="${GRAFANA_VERSION:-$(yq '.appVersion' "${CHART}/Chart.yaml")}"
LOKI_VERSION="${LOKI_VERSION:-$(yq '.appVersion' "${ROOT_DIR}/loki/loki/Chart.yaml")}"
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
logs_rule_names="$(yq -o json '[.rules[] | select(.datasource == "logs") | .name]' "${RULES_FILE}")"
logs_rule_count="$(jq length <<<"${logs_rule_names}")"
metrics='select(.data[0].model.datasource.type == "prometheus")'
logs='select(.data[0].model.datasource.type == "loki")'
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
check "every rule on victoriametrics or loki" "all(${group}.rules[]; .data[0].model.datasource.type | IN(\"prometheus\", \"loki\"))" "${v}"
check "metrics rules query the default data source, victoriametrics" "all(${group}.rules[] | ${metrics}; .data[0].datasourceUid == \"victoriametrics\" and .data[0].model.datasource.uid == \"victoriametrics\")" "${v}"
check "the logs rules, and only they, query loki" "[${group}.rules[] | ${logs} | select(.data[0].datasourceUid == \"loki\" and .data[0].model.datasource.uid == \"loki\") | .title] == ${logs_rule_names} and ${logs_rule_count} > 0" "${v}"
check "logs rules' thresholds, the values' defaults, replace their placeholders" "([${group}.rules[] | ${logs} | select(.title == \"KubePodLogErrors\" and .for == \"5m\" and (.data[0].model.expr | contains(\"[5m])\") and endswith(\") > 10\")) and (.annotations.description | contains(\"in the last 5m, more than 10, for 5m\")))] | length) == 1 and ([${group}.rules[] | ${logs} | select(.title == \"KubePodLogWarnings\" and .for == \"15m\" and (.data[0].model.expr | endswith(\") > 100\")))] | length) == 1" "${v}"
check "resource rules' thresholds, the values' defaults, replace their placeholders" "([${group}.rules[] | select(.title == \"KubeContainerCPUHigh\" and .for == \"1m\" and (.data[0].model.expr | endswith(\") > 0.75\")) and .annotations.summary == \"Container is using more than 75% of its CPU limit.\" and (.annotations.description | contains(\"for more than 1m, above 75%\")))] | length) == 1 and ([${group}.rules[] | select(.title == \"KubeNodeMemoryHigh\" and .for == \"1m\" and (.data[0].model.expr | endswith(\" > 0.7\")))] | length) == 1" "${v}"
check "no placeholders left" "[${group}.rules[] | .. | select(type == \"string\") | select(test(\"__(WINDOW|COUNT|FOR|PERCENT|RATIO)__\"))] | length == 0" "${v}"
check "logs rules have a logs_query annotation for their pod's container" "all(${group}.rules[] | ${logs}; .annotations.logs_query | contains(\"k8s_pod_name=\\\"{{\\\"{{\\\"}} \$labels.pod }}\\\"\"))" "${v}"
check "logs rules relabel k8s_cluster_name as cluster" "all(${group}.rules[] | ${logs}; .data[0].model.expr | contains(\"\\\"cluster\\\", \\\"\$1\\\", \\\"k8s_cluster_name\\\"\"))" "${v}"
check "condition C, a threshold on B, a math expression on A" "all(${group}.rules[]; .condition == \"C\" and [.data[].refId] == [\"A\", \"B\", \"C\"] and .data[1].model.type == \"math\" and .data[2].model.type == \"threshold\")" "${v}"
check "instant queries" "all(${group}.rules[] | ${metrics}; .data[0].model.instant == true) and all(${group}.rules[] | ${logs}; .data[0].model.queryType == \"instant\")" "${v}"
check "for, severity, summary, description and runbook_url" "all(${group}.rules[]; (.for | test(\"^[0-9]+[smh]\$\")) and (.labels.severity | IN(\"critical\", \"warning\")) and .annotations.summary != \"\" and .annotations.description != \"\" and (.annotations.runbook_url | startswith(\"https://\")))" "${v}"
check "No data is OK and errors alert" "all(${group}.rules[]; .noDataState == \"OK\" and .execErrState == \"Error\")" "${v}"
check "no contact point" "all(${group}.rules[]; .notification_settings == null)" "${v}"
check "every query but absent()'s keeps cluster" "all(${group}.rules[] | select(.title != \"KubernetesMetricsAbsent\"); .data[0].model.expr | test(\"by \\\\([^)]*cluster\"))" "${v}"
check "annotations escaped for tpl, \$ isn't, Grafana reads annotations raw" "${group}.rules[0].annotations.description | contains(\"{{\\\"{{\\\"}} \$labels.container }}\")" "${v}"
check "the math expression, which Grafana reads raw" "${group}.rules[0].data[1].model.expression == \"is_number(\$A) || is_nan(\$A) || is_inf(\$A)\"" "${v}"
check "no data source has data-source-managed rules, so Grafana doesn't probe for a ruler" '[.datasources."datasources.yaml".datasources[] | select(.type | IN("prometheus", "loki")) | select(.jsonData.manageAlerts != false) | .uid] == []' "${v}"
check "mixin runbooks" "${group}.rules[0].annotations.runbook_url == \"https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubepodcrashlooping\"" "${v}"
check "the Flux rules query gotk_resource_info, for not Ready and stuck objects" "([${group}.rules[] | select(.title == \"FluxReconciliationFailure\" and .for == \"10m\" and (.data[0].model.expr | contains(\"gotk_resource_info{ready=\\\"False\\\"\")))] | length) == 1 and ([${group}.rules[] | select(.title == \"FluxReconciliationStuck\" and .for == \"30m\" and (.data[0].model.expr | contains(\"gotk_resource_info{ready=\\\"Unknown\\\"\")))] | length) == 1" "${v}"

check "ExternalSecretNotReady queries externalsecrets_resource_info for Ready False, by kind, namespace, name and reason" "([${group}.rules[] | select(.title == \"ExternalSecretNotReady\" and .for == \"15m\" and (.data[0].model.expr | contains(\"externalsecrets_resource_info{ready=\\\"False\\\"}\") and contains(\"by (cluster, kind, namespace, name, reason)\")))] | length) == 1" "${v}"

echo "--- alerting.rules with Mimir"
render "${work}/mimir.yaml" --set alerting.rules.enabled=true --set datasources.mimir.enabled=true --set datasources.default=mimir
check "rules query the default data source, mimir" "all(${group}.rules[] | ${metrics}; .data[0].datasourceUid == \"mimir\") and ([${group}.rules[] | ${logs}] | length) == ${logs_rule_count}" "${work}/mimir.yaml"
render "${work}/both.yaml" --set alerting.rules.enabled=true --set datasources.mimir.enabled=true --set alerting.rules.datasource=mimir
check "rules query alerting.rules.datasource" "all(${group}.rules[] | ${metrics}; .data[0].datasourceUid == \"mimir\")" "${work}/both.yaml"
check "the default data source is unchanged" '[.datasources."datasources.yaml".datasources[] | select(.isDefault) | .uid] == ["victoriametrics"]' "${work}/both.yaml"
check "Mimir has no data-source-managed rules either" '[.datasources."datasources.yaml".datasources[] | select(.uid == "mimir" and .jsonData.manageAlerts == false)] | length == 1' "${work}/both.yaml"

echo "--- alerting.rules settings"
render "${work}/settings.yaml" --set alerting.rules.enabled=true --set 'alerting.rules.disabled={KubeJobFailed,KubeNodeNotReady}' \
    --set alerting.rules.labels.team=platform --set alerting.rules.interval=30s --set alerting.rules.folder=Alerts
check "disabled rules left out" "(${group}.rules | length) == (${rule_count} - 2) and ([${group}.rules[].title] | index(\"KubeJobFailed\") == null)" "${work}/settings.yaml"
check "extra labels" "all(${group}.rules[]; .labels.team == \"platform\" and .labels.severity != null)" "${work}/settings.yaml"
check "interval and folder" "${group}.interval == \"30s\" and ${group}.folder == \"Alerts\"" "${work}/settings.yaml"

echo "--- alerting.rules.logs thresholds"
render "${work}/thresholds.yaml" --set alerting.rules.enabled=true --set alerting.rules.logs.errors.window=10m \
    --set alerting.rules.logs.errors.count=3 --set alerting.rules.logs.errors.for=2m --set alerting.rules.logs.warnings.count=500
v="${work}/thresholds.yaml"
errors="(${group}.rules[] | select(.title == \"KubePodLogErrors\"))"
warnings="(${group}.rules[] | select(.title == \"KubePodLogWarnings\"))"
check "errors window, count and for" "${errors}.for == \"2m\" and (${errors}.data[0].model.expr | contains(\"[10m])\") and endswith(\") > 3\"))" "${v}"
check "errors description" "${errors}.annotations.description | contains(\"in the last 10m, more than 3, for 2m\")" "${v}"
check "warnings count, and the defaults it doesn't set" "${warnings}.for == \"15m\" and (${warnings}.data[0].model.expr | contains(\"[5m])\") and endswith(\") > 500\"))" "${v}"

echo "--- alerting.rules.resources thresholds"
render "${work}/resources.yaml" --set alerting.rules.enabled=true --set alerting.rules.resources.containerCPU.percent=90 \
    --set alerting.rules.resources.containerCPU.for=5m --set alerting.rules.resources.containerMemory.percent=5 \
    --set alerting.rules.resources.nodeCPU.for=10m --set alerting.rules.resources.nodeMemory.percent=100
v="${work}/resources.yaml"
rule() { echo "(${group}.rules[] | select(.title == \"$1\"))"; }
check "container CPU percent and for" "$(rule KubeContainerCPUHigh).for == \"5m\" and ($(rule KubeContainerCPUHigh).data[0].model.expr | endswith(\") > 0.9\")) and ($(rule KubeContainerCPUHigh).annotations.description | contains(\"for more than 5m, above 90%\"))" "${v}"
check "container memory percent, and the for it doesn't set" "$(rule KubeContainerMemoryHigh).for == \"1m\" and ($(rule KubeContainerMemoryHigh).data[0].model.expr | endswith(\") > 0.05\")) and $(rule KubeContainerMemoryHigh).annotations.summary == \"Container is using more than 5% of its memory limit.\"" "${v}"
check "node CPU for, and the percent it doesn't set" "$(rule KubeNodeCPUHigh).for == \"10m\" and ($(rule KubeNodeCPUHigh).data[0].model.expr | endswith(\" > 0.75\")) and ($(rule KubeNodeCPUHigh).annotations.description | contains(\"for more than 10m, above 75%\"))" "${v}"
check "node memory 100%" "$(rule KubeNodeMemoryHigh).data[0].model.expr | endswith(\" > 1\")" "${v}"

echo "--- alerting.rules without the logs rules"
render "${work}/nologs.yaml" --set alerting.rules.enabled=true --set alerting.rules.logsDatasource=""
check "logsDatasource \"\" leaves out the logs rules" "(${group}.rules | length) == (${rule_count} - ${logs_rule_count}) and ([${group}.rules[] | ${logs}] | length) == 0" "${work}/nologs.yaml"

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
expect_failure "a logs data source that isn't provisioned" "alerting.rules.logsDatasource is nope, which is not a provisioned data source" \
    --set alerting.rules.logsDatasource=nope
expect_failure "a Prometheus logs data source" "alerting.rules.logsDatasource is victoriametrics, a prometheus data source" \
    --set alerting.rules.logsDatasource=victoriametrics
expect_failure "a logs window that isn't a duration" "alerting.rules.logs.errors.window must be a duration" \
    --set alerting.rules.logs.errors.window=five
expect_failure "a logs for that isn't a duration" "alerting.rules.logs.warnings.for must be a duration" \
    --set alerting.rules.logs.warnings.for=10
expect_failure "a logs count that isn't a whole number" "alerting.rules.logs.errors.count must be a whole number" \
    --set alerting.rules.logs.errors.count=1.5
expect_failure "a resources percent that isn't a whole number" "alerting.rules.resources.containerCPU.percent must be a whole number from 1 to 100" \
    --set alerting.rules.resources.containerCPU.percent=87.5
expect_failure "a resources percent above 100" "alerting.rules.resources.nodeMemory.percent must be a whole number from 1 to 100" \
    --set alerting.rules.resources.nodeMemory.percent=101
expect_failure "a resources percent of 0" "alerting.rules.resources.nodeCPU.percent must be a whole number from 1 to 100" \
    --set alerting.rules.resources.nodeCPU.percent=0
expect_failure "a resources for that isn't a duration" "alerting.rules.resources.containerMemory.for must be a duration" \
    --set alerting.rules.resources.containerMemory.for=1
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
# The metrics rules, with Grafana's $values.A, guarded by with, as Prometheus' $value, $$ in sub's replacement, and a
# resources rule's thresholds' placeholders replaced by sample values
# shellcheck disable=SC2016
yq '{"groups": [{"name": "kubernetes", "rules": [.rules[] | select(.datasource != "logs") | {"alert": .name,
    "expr": .expr, "for": (.for // "__FOR__"), "labels": {"severity": .severity}, "annotations": {"summary": .summary,
    "description": (.description | sub("[$]values[.]A[.]Value", "$$value") | sub("[$]values[.]A", "$$value"))}}]}]}' \
    "${RULES_FILE}" | sed -e 's/__RATIO__/0.75/g' -e 's/__PERCENT__/75/g' -e 's/__FOR__/1m/g' >"${work}/prometheus-rules.yaml"
"${work}/promtool" check rules "${work}/prometheus-rules.yaml" || fail "promtool check rules"

echo "--- Grafana ${GRAFANA_VERSION} evaluates the rules on VictoriaMetrics ${VM_VERSION} and Loki ${LOKI_VERSION}"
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
echo "--- the rules' annotations expand as Grafana expands them, with and without values"
(cd "${ROOT_DIR}/grafana/rules-template-test" && RULES="${work}/provisioning/alerting/rules.yaml" go test -count=1 -v ./...) ||
    fail "grafana/rules-template-test"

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

curl -sSfL -o "${work}/loki.zip" \
    "https://github.com/grafana/loki/releases/download/v${LOKI_VERSION}/loki-linux-${arch}.zip"
curl -sSfL -o "${work}/loki.sha256" "https://github.com/grafana/loki/releases/download/v${LOKI_VERSION}/SHA256SUMS"
(cd "${work}" && grep -E " [*]?loki-linux-${arch}.zip\$" loki.sha256 | sed -E "s/ [*]?loki-.*/ loki.zip/" | sha256sum -c --quiet)
python3 -I -m zipfile -e "${work}/loki.zip" "${work}"
chmod +x "${work}/loki-linux-${arch}"

vm_port=18428
grafana_port=13000
loki_port=13100
"${work}/victoria-metrics-prod" -storageDataPath="${work}/vm-data" -httpListenAddr="127.0.0.1:${vm_port}" \
    -retentionPeriod=1d -search.latencyOffset=0s -search.disableCache >"${work}/vm.log" 2>&1 &
pids+=("$!")
# Loki as the loki chart runs it, with structured metadata, which detected_level is, and log level discovery
cat >"${work}/loki.yaml" <<YAML
auth_enabled: false
server:
  http_listen_address: 127.0.0.1
  http_listen_port: ${loki_port}
  grpc_listen_address: 127.0.0.1
  grpc_listen_port: 19095
  log_level: warn
common:
  instance_addr: 127.0.0.1
  path_prefix: ${work}/loki-data
  replication_factor: 1
  ring:
    kvstore:
      store: inmemory
  storage:
    filesystem:
      chunks_directory: ${work}/loki-data/chunks
      rules_directory: ${work}/loki-data/rules
schema_config:
  configs:
    - from: "2024-01-01"
      store: tsdb
      object_store: filesystem
      schema: v13
      index:
        prefix: index_
        period: 24h
limits_config:
  allow_structured_metadata: true
  discover_log_levels: true
  reject_old_samples: false
pattern_ingester:
  enabled: false
analytics:
  reporting_enabled: false
YAML
"${work}/loki-linux-${arch}" -config.file="${work}/loki.yaml" >"${work}/loki.log" 2>&1 &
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
  - name: Loki
    uid: loki
    type: loki
    access: proxy
    url: http://127.0.0.1:${loki_port}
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
kube_pod_container_resource_limits{namespace="apps",pod="cpu-warn",container="app",resource="cpu",unit="core"} 1
kube_pod_container_resource_limits{namespace="apps",pod="cpu-crit",container="app",resource="cpu",unit="core"} 1
kube_pod_container_resource_limits{namespace="apps",pod="cpu-ok",container="app",resource="cpu",unit="core"} 1
kube_pod_container_resource_limits{namespace="apps",pod="mem-warn",container="app",resource="memory",unit="byte"} 1000
kube_pod_container_resource_limits{namespace="apps",pod="mem-crit",container="app",resource="memory",unit="byte"} 1000
kube_pod_container_resource_limits{namespace="apps",pod="mem-ok",container="app",resource="memory",unit="byte"} 1000
gotk_resource_info{customresource_group="kustomize.toolkit.fluxcd.io",customresource_kind="Kustomization",customresource_version="v1",exported_namespace="flux-system",name="waiting",ready="False",suspended="false"} 1
gotk_resource_info{customresource_group="kustomize.toolkit.fluxcd.io",customresource_kind="Kustomization",customresource_version="v1",exported_namespace="flux-system",name="healthy",ready="True",suspended="false"} 1
gotk_resource_info{customresource_group="kustomize.toolkit.fluxcd.io",customresource_kind="Kustomization",customresource_version="v1",exported_namespace="flux-system",name="paused",ready="False",suspended="true"} 1
gotk_resource_info{customresource_group="helm.toolkit.fluxcd.io",customresource_kind="HelmRelease",customresource_version="v2",exported_namespace="flux-system",name="reconciling",ready="Unknown",suspended="false"} 1
gotk_resource_info{customresource_group="helm.toolkit.fluxcd.io",customresource_kind="HelmRelease",customresource_version="v2",namespace="apps",name="web",ready="False"} 1
externalsecrets_resource_info{customresource_group="external-secrets.io",customresource_kind="PushSecret",customresource_version="v1alpha1",exported_namespace="grafana",name="viewer-token",ready="False",reason="Errored"} 1
externalsecrets_resource_info{customresource_group="external-secrets.io",customresource_kind="ExternalSecret",customresource_version="v1beta1",exported_namespace="apps",name="db-creds",ready="False",reason="SecretSyncedError"} 1
externalsecrets_resource_info{customresource_group="external-secrets.io",customresource_kind="ExternalSecret",customresource_version="v1beta1",exported_namespace="apps",name="synced",ready="True",reason="SecretSynced"} 1
externalsecrets_resource_info{customresource_group="external-secrets.io",customresource_kind="PushSecret",customresource_version="v1alpha1",exported_namespace="apps",name="pushed",ready="True",reason="Synced"} 1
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
# cadvisor's and node-exporter's gauges: containers using 75%, 85% and 50% of their memory limit, and one with no
# limit, a pod's own series, container "", and nodes using 50%, 75% and 90% of their memory
cat >"${work}/usage.prom" <<'PROM'
container_memory_working_set_bytes{cluster="test",job="kubelet",metrics_path="/metrics/cadvisor",node="n1",namespace="apps",pod="mem-warn",container="app"} 750
container_memory_working_set_bytes{cluster="test",job="kubelet",metrics_path="/metrics/cadvisor",node="n1",namespace="apps",pod="mem-crit",container="app"} 850
container_memory_working_set_bytes{cluster="test",job="kubelet",metrics_path="/metrics/cadvisor",node="n1",namespace="apps",pod="mem-crit",container=""} 900
container_memory_working_set_bytes{cluster="test",job="kubelet",metrics_path="/metrics/cadvisor",node="n1",namespace="apps",pod="mem-ok",container="app"} 500
container_memory_working_set_bytes{cluster="test",job="kubelet",metrics_path="/metrics/cadvisor",node="n1",namespace="apps",pod="mem-nolimit",container="app"} 5000
node_memory_MemTotal_bytes{cluster="test",job="node-exporter",node="cool"} 1000
node_memory_MemAvailable_bytes{cluster="test",job="node-exporter",node="cool"} 500
node_memory_MemTotal_bytes{cluster="test",job="node-exporter",node="warm"} 1000
node_memory_MemAvailable_bytes{cluster="test",job="node-exporter",node="warm"} 250
node_memory_MemTotal_bytes{cluster="test",job="node-exporter",node="hot"} 1000
node_memory_MemAvailable_bytes{cluster="test",job="node-exporter",node="hot"} 100
PROM
# Counters and their rate per second: containers using 80%, 95% and 50% of a 1 CPU limit, and 3 CPUs with no limit,
# and nodes with two CPUs 50%, 80% and 95% busy
cat >"${work}/counters.prom" <<'PROM'
container_cpu_usage_seconds_total{cluster="test",job="kubelet",metrics_path="/metrics/cadvisor",node="n1",namespace="apps",pod="cpu-warn",container="app"} 0.8
container_cpu_usage_seconds_total{cluster="test",job="kubelet",metrics_path="/metrics/cadvisor",node="n1",namespace="apps",pod="cpu-crit",container="app"} 0.95
container_cpu_usage_seconds_total{cluster="test",job="kubelet",metrics_path="/metrics/cadvisor",node="n1",namespace="apps",pod="cpu-ok",container="app"} 0.5
container_cpu_usage_seconds_total{cluster="test",job="kubelet",metrics_path="/metrics/cadvisor",node="n1",namespace="apps",pod="cpu-nolimit",container="app"} 3
node_cpu_seconds_total{cluster="test",job="node-exporter",node="cool",cpu="0",mode="idle"} 0.5
node_cpu_seconds_total{cluster="test",job="node-exporter",node="cool",cpu="1",mode="idle"} 0.5
node_cpu_seconds_total{cluster="test",job="node-exporter",node="warm",cpu="0",mode="idle"} 0.2
node_cpu_seconds_total{cluster="test",job="node-exporter",node="warm",cpu="1",mode="idle"} 0.2
node_cpu_seconds_total{cluster="test",job="node-exporter",node="hot",cpu="0",mode="idle"} 0.05
node_cpu_seconds_total{cluster="test",job="node-exporter",node="hot",cpu="1",mode="idle"} 0.05
node_cpu_seconds_total{cluster="test",job="node-exporter",node="hot",cpu="0",mode="user"} 0.95
node_cpu_seconds_total{cluster="test",job="node-exporter",node="hot",cpu="1",mode="user"} 0.95
PROM

# push_counters <file of series and rates> [<offset in seconds>...]: writes each counter at now minus each offset, as
# rate * time, so its rate is the one in the file
function push_counters() {
    local file="$1" now offset
    shift
    now="$(date +%s)"
    for offset in "$@"; do
        awk -v t=$((now - offset)) '{ printf "%s %.3f %d000\n", $1, $2 * t, t }' "${file}"
    done | curl -sSf --data-binary @- "http://127.0.0.1:${vm_port}/api/v1/import/prometheus"
}

# Pods' logs, sent to Loki with OTLP as the otel gateway does, in cluster test, namespace apps. Every 10s noisy logs an
# ERROR line, textual a line with no severity, level=error in its text, chatty 10 WARN lines and calm 10 INFO lines.
# quiet logs 3 ERROR lines in the history, too few to fire
cat >"${work}/loki-push.py" <<'LOKIPUSH'
import json, sys, time, urllib.request
url, history = sys.argv[1], sys.argv[2] == "history"
now = time.time()
every = [("noisy", "ERROR", 17, "failed to connect to the database"),
         ("textual", "", 0, 'level=error msg="request failed" status=500')]
every += [("chatty", "WARN", 13, f"slow request {i}") for i in range(10)]
every += [("calm", "INFO", 9, f"request served {i}") for i in range(10)]
lines = [(offset, *line) for offset in (range(290, 0, -10) if history else [0]) for line in every]
if history:
    lines += [(offset, "quiet", "ERROR", 17, f"error {offset}") for offset in (30, 20, 10)]
pods = {}
for i, (offset, pod, text, number, body) in enumerate(lines):
    record = {"timeUnixNano": str(int((now - offset) * 1e9) + i), "body": {"stringValue": body}}
    if text:
        record.update(severityText=text, severityNumber=number)
    pods.setdefault(pod, []).append(record)
resource_logs = [{"resource": {"attributes": [{"key": k, "value": {"stringValue": v}} for k, v in (
    ("k8s.cluster.name", "test"), ("k8s.namespace.name", "apps"), ("k8s.pod.name", pod), ("k8s.container.name", "app"),
    ("service.name", pod))]},
    "scopeLogs": [{"logRecords": records}]} for pod, records in pods.items()]
request = urllib.request.Request(url, json.dumps({"resourceLogs": resource_logs}).encode(),
                                 {"Content-Type": "application/json"})
urllib.request.urlopen(request, timeout=10).read()
LOKIPUSH
# push_logs history|now
function push_logs() {
    python3 -I "${work}/loki-push.py" "http://127.0.0.1:${loki_port}/otlp/v1/logs" "$1"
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
# Flux HelmReleases whose Ready condition changes, as helm-controller's retries switch it between False and Unknown:
# flapping was False, then Unknown for 6 minutes while it retried, and is False again, retrying was False and has been
# Unknown, retrying, for 9 minutes, and recovered was False and has been True for 4 minutes
# flux_hr <name> <ready>: the HelmRelease's gotk_resource_info series
function flux_hr() {
    printf 'gotk_resource_info{cluster="test",job="kube-state-metrics",customresource_group="helm.toolkit.fluxcd.io",customresource_kind="HelmRelease",customresource_version="v2",exported_namespace="apps",name="%s",ready="%s",suspended="false"} 1\n' "$1" "$2"
}
flux_hr flapping False >"${work}/flux-flapping-false.prom"
flux_hr flapping Unknown >"${work}/flux-flapping-unknown.prom"
flux_hr retrying False >"${work}/flux-retrying-false.prom"
flux_hr retrying Unknown >"${work}/flux-retrying-unknown.prom"
flux_hr recovered False >"${work}/flux-recovered-false.prom"
flux_hr recovered True >"${work}/flux-recovered-true.prom"
cat "${work}/flux-flapping-false.prom" "${work}/flux-retrying-unknown.prom" "${work}/flux-recovered-true.prom" >"${work}/flux-now.prom"
push "${work}/oom-before.prom" 900 840 780 720 660 600 540 480 420 360
push "${work}/gone.prom" 1800 1740 1680 1620 1560 1500 1440 1380 1320 1260 1200
push "${work}/samples.prom" 600 540 480 420 360 300 240 180 120 60
push "${work}/steady.prom" 600 540 480 420 360 300 240 180 120 60
push "${work}/oom-after.prom" 300 240 180 120 60
flux_history_now="$(date +%s)"
push "${work}/flux-flapping-false.prom" 1500 1440 1380 1320 1260 1200 1140
push "${work}/flux-flapping-unknown.prom" 1080 1020 960 900 840 780 720
push "${work}/flux-flapping-false.prom" 660 600 540 480 420 360 300 240 180 120 60
push "${work}/flux-retrying-false.prom" 1200 1140 1080 1020 960 900 840 780 720 660 600
push "${work}/flux-retrying-unknown.prom" 540 480 420 360 300 240 180 120 60
push "${work}/flux-recovered-false.prom" 1200 1140 1080 1020 960 900 840 780 720 660 600 540 480 420 360 300
push "${work}/flux-recovered-true.prom" 240 180 120 60
push "${work}/usage.prom" 600 540 480 420 360 300 240 180 120 60
push_counters "${work}/counters.prom" 600 540 480 420 360 300 240 180 120 110 100 90 80 70 60 50 40 30 20 10
for _ in $(seq 1 60); do
    curl -sf "http://127.0.0.1:${loki_port}/ready" >/dev/null && break
    sleep 1
done
if ! curl -sf "http://127.0.0.1:${loki_port}/ready" >/dev/null; then
    fail "Loki isn't ready"
    tail -50 "${work}/loki.log" >&2
fi
push_logs history || fail "pushing logs to Loki"
(
    while true; do
        push "${work}/samples.prom" 0
        push "${work}/steady.prom" 0
        push "${work}/oom-after.prom" 0
        push "${work}/flux-now.prom" 0
        push "${work}/usage.prom" 0
        push_counters "${work}/counters.prom" 0
        push_logs now || true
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
  "KubeContainerCPUHigh": [{"namespace": "apps", "pod": "cpu-warn", "container": "app"}, {"namespace": "apps", "pod": "cpu-crit", "container": "app"}],
  "KubeContainerMemoryHigh": [{"namespace": "apps", "pod": "mem-warn", "container": "app"}, {"namespace": "apps", "pod": "mem-crit", "container": "app"}],
  "KubeNodeCPUHigh": [{"node": "warm"}, {"node": "hot"}],
  "KubeNodeMemoryHigh": [{"node": "warm"}, {"node": "hot"}],
  "KubePodLogErrors": [{"namespace": "apps", "pod": "noisy", "container": "app"}, {"namespace": "apps", "pod": "textual", "container": "app"}],
  "KubePodLogWarnings": [{"namespace": "apps", "pod": "chatty", "container": "app"}],
  "FluxReconciliationFailure": [{"customresource_kind": "Kustomization", "namespace": "flux-system", "name": "waiting"}, {"customresource_kind": "HelmRelease", "namespace": "apps", "name": "web"}, {"customresource_kind": "HelmRelease", "namespace": "apps", "name": "flapping"}, {"customresource_kind": "HelmRelease", "namespace": "apps", "name": "retrying"}],
  "FluxReconciliationStuck": [{"customresource_kind": "HelmRelease", "namespace": "flux-system", "name": "reconciling"}, {"customresource_kind": "HelmRelease", "namespace": "apps", "name": "retrying"}],
  "ExternalSecretNotReady": [{"kind": "PushSecret", "namespace": "grafana", "name": "viewer-token", "reason": "Errored"}, {"kind": "ExternalSecret", "namespace": "apps", "name": "db-creds", "reason": "SecretSyncedError"}],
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
    if grep -E 'level=error.*Error in expanding template' "${work}/grafana.log" >&2; then
        fail "Grafana logged errors expanding the rules' annotations"
    fi
    jq -e '[.data.groups[].rules[] | select(.name == "KubePodCrashLooping") | .alerts[0].annotations.description][0] |
        contains("Container app of pod apps/crash in cluster test")' "${rules_json}" >/dev/null ||
        fail "KubePodCrashLooping's description isn't rendered with its labels"
    # shellcheck disable=SC2016
    description='[.data.groups[].rules[] | select(.name == $name) | .alerts[] | select(.labels[$key] == $value) | .annotations.description][0]'
    jq -e --arg name KubeNodeCPUHigh --arg key node --arg value hot "${description} |
        test(\"Node hot in cluster test has used 9[0-9](\\\\.[0-9]+)?% of its CPU\")" "${rules_json}" >/dev/null ||
        fail "KubeNodeCPUHigh's description doesn't have the CPU usage as a percentage: $(jq -c --arg name KubeNodeCPUHigh --arg key node --arg value hot "${description}" "${rules_json}")"
    jq -e --arg name KubePodLogErrors --arg key pod --arg value noisy "${description} |
        test(\"Container app of pod apps/noisy in cluster test logged [0-9]+ error lines in the last 5m, more than 10, for 5m\")" "${rules_json}" >/dev/null ||
        fail "KubePodLogErrors' description doesn't have the number of lines: $(jq -c --arg name KubePodLogErrors --arg key pod --arg value noisy "${description}" "${rules_json}")"
    jq -e --arg name FluxReconciliationFailure --arg key name --arg value web "${description} |
        startswith(\"Flux HelmRelease apps/web in cluster test has had its Ready condition False\")" "${rules_json}" >/dev/null ||
        fail "FluxReconciliationFailure's description doesn't name the object: $(jq -c --arg name FluxReconciliationFailure --arg key name --arg value web "${description}" "${rules_json}")"
    jq -e --arg name ExternalSecretNotReady --arg key name --arg value viewer-token "${description} |
        startswith(\"PushSecret grafana/viewer-token in cluster test has had its Ready condition False, reason Errored, for 15 minutes.\")" "${rules_json}" >/dev/null ||
        fail "ExternalSecretNotReady's description doesn't name the object and its reason: $(jq -c --arg name ExternalSecretNotReady --arg key name --arg value viewer-token "${description}" "${rules_json}")"
    # shellcheck disable=SC2016
    jq -e '[.data.groups[].rules[] | select(.name == "KubePodLogErrors") | .alerts[] | select(.labels.pod == "noisy") | .annotations.logs_query][0] ==
        "{k8s_cluster_name=\"test\", k8s_namespace_name=\"apps\", k8s_pod_name=\"noisy\", k8s_container_name=\"app\"} | detected_level=~\"error|critical|fatal\""' "${rules_json}" >/dev/null ||
        fail "KubePodLogErrors' logs_query isn't rendered with its labels: $(jq -c '[.data.groups[].rules[] | select(.name == "KubePodLogErrors") | .alerts[].annotations.logs_query]' "${rules_json}")"
fi

# FluxReconciliationFailure must stay firing while a HelmRelease's Ready switches between False and Unknown, as its for
# needs the series every evaluation, so check its query over the history: flapping and retrying have a series at every
# step since they were first False, and recovered none once it is True
echo "--- FluxReconciliationFailure bridges a HelmRelease's retries"
flux_expr="$(yq '.rules[] | select(.name == "FluxReconciliationFailure") | .expr' "${RULES_FILE}")"
flux_range="${work}/flux-range.json"
if curl -sSfG "http://127.0.0.1:${vm_port}/api/v1/query_range" --data-urlencode "query=${flux_expr}" \
    --data-urlencode "start=$((flux_history_now - 1380))" --data-urlencode "end=$((flux_history_now - 30))" \
    --data-urlencode "step=60s" --data-urlencode "nocache=1" >"${flux_range}"; then
    # flux_steps <name>: the timestamps, relative to the history's now, at which the query has a series for the object
    function flux_steps() {
        jq -c --arg name "$1" --argjson now "${flux_history_now}" \
            '[.data.result[] | select(.metric.name == $name) | .values[][0] | . - $now | floor]' "${flux_range}"
    }
    for name in flapping retrying; do
        steps="$(flux_steps "${name}")"
        first=-1380
        [[ "${name}" == retrying ]] && first=-1140
        jq -e --argjson first "${first}" 'length > 0 and min <= $first + 60 and max >= -90 and
            ([range(1; length) as $i | .[$i] - .[$i - 1]] | all(. <= 60))' <<<"${steps}" >/dev/null ||
            fail "FluxReconciliationFailure's query has gaps for ${name}, which kept failing and retrying: at ${steps}s"
    done
    steps="$(flux_steps recovered)"
    jq -e 'length > 0 and min <= -1000 and max <= -180' <<<"${steps}" >/dev/null ||
        fail "FluxReconciliationFailure's query wasn't there while recovered was False, or stayed once it was True: at ${steps}s"
    jq -e '[.data.result[].metric.name] | unique == ["flapping", "recovered", "retrying", "waiting", "web"]' "${flux_range}" >/dev/null ||
        fail "FluxReconciliationFailure's query returned other objects: $(jq -c '[.data.result[].metric.name] | unique' "${flux_range}")"
else
    fail "querying FluxReconciliationFailure's expr over the history"
fi

# The Kubernetes / Logs dashboard's Level variable selects lines on Loki's detected_level, so check its panels' queries
# on the same logs, with its variables as Grafana substitutes them: the test logs have no log_iostream, so $stream is .*
echo "--- the Kubernetes / Logs dashboard's queries select on level"
logs_dashboard="${CHART}/dashboards/kubernetes/k8s-logs.json"
# dashboard_query <panel title> <level>: the panel's query with the dashboard's variables replaced
# shellcheck disable=SC2016
function dashboard_query() {
    jq -r --arg title "$1" '.panels[] | select(.title == $title) | .targets[0].expr' "${logs_dashboard}" |
        sed -e 's/\$cluster/test/g' -e 's/\$namespace/apps/g' -e 's/\$pod/.+/g' -e 's/\$container/.+/g' \
            -e 's/\$stream/.*/g' -e 's/\$search//g' -e 's/\[\$__auto\]/[1m]/g' -e "s/\\\$level/$2/g"
}
# loki_query <query>: the query's result over the last 10 minutes
function loki_query() {
    curl -sSfG "http://127.0.0.1:${loki_port}/loki/api/v1/query_range" --data-urlencode "query=$1" \
        --data-urlencode "start=$(($(date +%s) - 600))000000000" --data-urlencode "limit=5000"
}
declare -A want_pods=(
    ["warn"]='["chatty"]'
    ["info"]='["calm"]'
    ["error"]='["noisy","quiet","textual"]'
    ["error|warn"]='["chatty","noisy","quiet","textual"]'
    [".*"]='["calm","chatty","noisy","quiet","textual"]'
)
for level in "${!want_pods[@]}"; do
    query="$(dashboard_query Logs "${level}")"
    got="$(loki_query "${query}" | jq -c '[.data.result[].stream.k8s_pod_name] | unique')" || got="query failed"
    [[ "${got}" == "${want_pods[${level}]}" ]] ||
        fail "Logs panel with level ${level}: lines from pods ${got}, wanted ${want_pods[${level}]}, query ${query}"
    query="$(dashboard_query "Log lines by level" "${level}")"
    got="$(loki_query "${query}" | jq -c '[.data.result[].metric.detected_level] | unique')" || got="query failed"
    want="$(jq -nc --arg l "${level}" '[$l | select(. != ".*") | splits("[|]")] | sort')"
    [[ "${level}" == ".*" ]] && want='["error","info","warn"]'
    [[ "${got}" == "${want}" ]] ||
        fail "Log lines by level panel with level ${level}: levels ${got}, wanted ${want}, query ${query}"
done
# The other panels and the Hosts / Logs dashboard select on it the same way
for dashboard in k8s-logs host-logs; do
    jq -e 'all(.panels[].targets[].expr; contains("| detected_level=~\"$level\"")) and
        ([.templating.list[] | select(.name == "level" and .multi and .includeAll and .allValue == ".*")] | length == 1)' \
        "${CHART}/dashboards/kubernetes/${dashboard}.json" >/dev/null ||
        fail "${dashboard}.json: not every panel selects on a multi-value \$level variable whose All is .*"
done

if ((failures > 0)); then
    echo "${failures} alerting.rules checks failed" >&2
    exit 1
fi
echo "alerting.rules checks passed"
