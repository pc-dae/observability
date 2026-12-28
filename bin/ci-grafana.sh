#!/usr/bin/env bash

# Checks the grafana chart, for CI, see .github/workflows/ci.yaml: every dashboard is valid JSON with a title and a
# unique uid, the chart lints and renders, its alerting.github values, bin/ci-grafana-alerting.sh, its alerting.rules,
# bin/ci-grafana-rules.sh, and its serviceAccountTokens, bin/ci-grafana-tokens.sh. The Tempo data source is only
# provisioned when datasources.tempo.enabled is true, its span to logs query reaches Grafana with its variables escaped,
# so they are not expanded as environment variables, and its service map uses datasources.tempo.serviceMapDatasource or
# the default data source.
# Usage: bin/ci-grafana.sh
# Version: 1.4

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART="${ROOT}/grafana/grafana"

python3 -I - "${CHART}/dashboards" <<'EOF'
import json, pathlib, sys

failures = []
uids = {}
for path in sorted(pathlib.Path(sys.argv[1]).rglob("*.json")):
    try:
        dashboard = json.loads(path.read_text())
    except ValueError as e:
        failures.append(f"{path}: invalid JSON: {e}")
        continue
    if not dashboard.get("title"):
        failures.append(f"{path}: no title")
    uid = dashboard.get("uid")
    if uid:
        if uid in uids:
            failures.append(f"{path}: uid {uid} is also {uids[uid]}'s")
        uids[uid] = path
print(f"{len(uids)} dashboards with uids checked")
for failure in failures:
    print(f"FAIL: {failure}", file=sys.stderr)
sys.exit(1 if failures else 0)
EOF

helm dependency build "${CHART}" >/dev/null
helm lint "${CHART}"
helm template test "${CHART}" >/dev/null
echo "The grafana chart lints and renders"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
failures=0
# tempo_is <description> <jq expression on the Tempo data source, or null> <helm args...>
function tempo_is() {
    local description="$1" expression="$2"
    shift 2
    helm template test "${CHART}" --set clusterType=k8s "$@" |
        yq -o json 'select(.kind == "HelmRelease") | .spec.values.datasources["datasources.yaml"].datasources | map(select(.uid == "tempo")) | .[0]' \
        >"${work}/tempo.json"
    if [[ "$(jq -r "${expression}" "${work}/tempo.json")" == "true" ]]; then
        echo "ok: ${description}"
    else
        echo "FAIL: ${description}: $(cat "${work}/tempo.json")" >&2
        failures=$((failures + 1))
    fi
}
tempo_is "no Tempo data source by default" '. == null'
tempo_is "the Tempo data source, with the tempo chart's URL, the service map from the default data source" \
    '.type == "tempo" and .url == "http://tempo.tempo.svc:3200" and .jsonData.serviceMap.datasourceUid == "victoriametrics" and .jsonData.tracesToLogsV2.datasourceUid == "loki"' \
    --set datasources.tempo.enabled=true
tempo_is "the service map uses datasources.default, mimir" '.jsonData.serviceMap.datasourceUid == "mimir"' \
    --set datasources.tempo.enabled=true --set datasources.mimir.enabled=true --set datasources.default=mimir
tempo_is "the service map uses datasources.tempo.serviceMapDatasource" '.jsonData.serviceMap.datasourceUid == "mimir"' \
    --set datasources.tempo.enabled=true --set datasources.mimir.enabled=true --set datasources.tempo.serviceMapDatasource=mimir
# Grafana expands ${...} in provisioning files to environment variables, and $$ is a literal $. The upstream chart
# passes the data sources through tpl, which must leave the span to logs query as it is
helm template test "${CHART}" --set clusterType=k8s --set datasources.tempo.enabled=true |
    yq 'select(.kind == "HelmRelease") | .spec.values' >"${work}/values.yaml"
upstream_repo="$(yq -r .upstream.grafana.repository "${CHART}/values.yaml")"
upstream_version="$(yq -r .upstream.grafana.version "${CHART}/values.yaml")"
helm pull grafana --repo "${upstream_repo}" --version "${upstream_version}" --untar --untardir "${work}/upstream" >/dev/null
helm template grafana-upstream "${work}/upstream/grafana" -f "${work}/values.yaml" |
    yq 'select(.kind == "ConfigMap" and .metadata.name == "grafana") | .data["datasources.yaml"]' >"${work}/datasources.yaml"
# shellcheck disable=SC2016 # Grafana's own $${...}, not a shell expansion
if grep -qF 'k8s_pod_name="$${__span.tags["k8s.pod.name"]}"' "${work}/datasources.yaml"; then
    echo "ok: the upstream chart's datasources.yaml has the span to logs query, its \${__span...} variables escaped"
else
    echo "FAIL: the upstream chart's datasources.yaml doesn't have the span to logs query as it is" >&2
    grep -n 'span' "${work}/datasources.yaml" >&2 || true
    failures=$((failures + 1))
fi
if ((failures > 0)); then
    echo "${failures} Tempo data source check(s) failed" >&2
    exit 1
fi

"${ROOT}/bin/ci-grafana-alerting.sh"
"${ROOT}/bin/ci-grafana-rules.sh"
"${ROOT}/bin/ci-grafana-tokens.sh"
