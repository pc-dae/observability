#!/usr/bin/env bash

# Checks the grafana chart, for CI, see .github/workflows/ci.yaml: every dashboard is valid JSON with a title and a
# unique uid, the chart lints and renders, its alerting.github values, bin/ci-grafana-alerting.sh, and its alerting.rules,
# bin/ci-grafana-rules.sh.
# Usage: bin/ci-grafana.sh
# Version: 1.2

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

"${ROOT}/bin/ci-grafana-alerting.sh"
"${ROOT}/bin/ci-grafana-rules.sh"
