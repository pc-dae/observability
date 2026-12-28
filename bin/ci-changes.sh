#!/usr/bin/env bash

# Works out what a change affects, for the CI workflow, .github/workflows/ci.yaml. Prints name=value lines, for
# $GITHUB_OUTPUT, each true or false, which checks to run:
# - otel: the otel-cluster, otel-node, otel-gateway, otel-forwarder and host-config collector charts,
#   bin/ci-otel-collectors.sh
# - grafana: the grafana chart, its dashboards, its alert payload test, its alert rules and their template test, its
#   service account tokens, bin/ci-grafana.sh, and the loki chart's Chart.yaml, whose appVersion is the Loki the alert
#   rules' test runs
# - mimir: the mimir chart, bin/ci-mimir.sh
# - tempo: the tempo chart, bin/ci-tempo.sh
# - victoria_metrics: the victoria-metrics chart, bin/ci-victoria-metrics.sh
# - newrelic: the New Relic Terraform and its tofu-controller manifests, bin/ci-newrelic.sh
# - nragent: the nr-agent chart, its logs and data reduction settings, bin/ci-nr-agent.sh
# - charts: any Helm chart's version, bin/ci-chart-versions.sh
# - scripts: the CI scripts, shellcheck
# - workflows: the GitHub workflows, actionlint
# Usage: bin/ci-changes.sh <base commit> [<head commit>]
# Version: 1.12

set -euo pipefail

BASE="${1:?usage: ${0} <base commit> [<head commit>]}"
HEAD="${2:-HEAD}"

# A new branch's push has an all zero base, or a base that isn't in the clone: check everything
if [[ "${BASE}" =~ ^0+$ ]] || ! git cat-file -e "${BASE}^{commit}" 2>/dev/null; then
    files="$(git ls-files)"
else
    files="$(git diff --name-only "${BASE}" "${HEAD}")"
fi

function changed() {
    if grep -Eq "$1" <<<"${files}"; then echo true; else echo false; fi
}

echo "otel=$(changed '^(otel/(cluster|node|gateway|forwarder)/|otel/host/config/|lib/obs-lib/|bin/ci-otel-collectors\.sh)')"
echo "grafana=$(changed '^(grafana/grafana/|grafana/payload-test/|grafana/rules-template-test/|lib/obs-lib/|loki/loki/Chart\.yaml|bin/ci-grafana(-alerting|-rules|-tokens)?\.sh)')"
echo "mimir=$(changed '^(mimir/mimir/|lib/obs-lib/|bin/ci-mimir\.sh)')"
echo "tempo=$(changed '^(tempo/tempo/|lib/obs-lib/|bin/ci-tempo\.sh)')"
echo "victoria_metrics=$(changed '^(victoria-metrics/victoria-metrics/|lib/obs-lib/|bin/ci-victoria-metrics\.sh)')"
echo "newrelic=$(changed '^(newrelic/(terraform|flux)/|bin/ci-newrelic\.sh)')"
echo "nragent=$(changed '^(newrelic/nr-agent/|lib/obs-lib/|bin/ci-nr-agent\.sh)')"
echo "charts=$(changed '(^|/)(Chart\.yaml|values[^/]*\.yaml|templates/)|^grafana/grafana/|^bin/ci-chart-versions\.sh')"
echo "scripts=$(changed '^bin/ci-')"
echo "workflows=$(changed '^\.github/(workflows/|actionlint\.yaml)')"
