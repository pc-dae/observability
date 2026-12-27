#!/usr/bin/env bash

# Checks the victoria-metrics chart, for CI, see .github/workflows/ci.yaml: it lints and renders in single and cluster
# mode, and the upstream victoria-metrics-k8s-stack chart, at the version upstream.victoria-metrics-k8s-stack.version,
# renders with the HelmRelease's values and release name, including its hooks, with every label value, which includes
# each Job's name as Kubernetes adds it as the pods' job-name label, at most 63 characters. A longer one made the
# operator's pre-delete cleanup hook fail, so the HelmRelease could never be uninstalled, pc-dae/observability#45.
# Needs helm and yq.
# Usage: bin/ci-victoria-metrics.sh
# Version: 1.0

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART="${ROOT}/victoria-metrics/victoria-metrics"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

helm dependency build "${CHART}" >/dev/null
helm lint "${CHART}"

repo="$(yq -r '.upstream."victoria-metrics-k8s-stack".repository' "${CHART}/values.yaml")"
version="$(yq -r '.upstream."victoria-metrics-k8s-stack".version' "${CHART}/values.yaml")"
helm pull victoria-metrics-k8s-stack --repo "${repo}" --version "${version}" --untar --untardir "${work}/upstream" >/dev/null

for mode in single cluster; do
    echo "--- mode ${mode}"
    helm template victoria-metrics "${CHART}" -n victoria-metrics --set clusterType=k8s --set "mode=${mode}" >"${work}/${mode}.yaml"
    name="$(yq -r 'select(.kind == "HelmRelease") | .spec.releaseName // .metadata.name' "${work}/${mode}.yaml")"
    yq 'select(.kind == "HelmRelease") | .spec.values' "${work}/${mode}.yaml" >"${work}/${mode}-values.yaml"
    helm template "${name}" "${work}/upstream/victoria-metrics-k8s-stack" -n victoria-metrics \
        -f "${work}/${mode}-values.yaml" >"${work}/${mode}-upstream.yaml"
    echo "ok: the upstream chart ${version} renders as release ${name}"
    # Each Job's name, and every labels map's values, the resources' and their pod templates', one a line
    long="$(yq -r '
        (select(.kind == "Job") | .metadata.name),
        (.. | select(tag == "!!map") | select(has("labels")) | .labels | select(tag == "!!map") | .[] | tostring)
        ' "${work}/${mode}-upstream.yaml" | awk 'length($0) > 63' | sort -u)"
    if [[ -n "${long}" ]]; then
        fail "mode ${mode}: values longer than 63 characters:"$'\n'"${long}"
    else
        echo "ok: every label value and Job name is at most 63 characters"
    fi
    if [[ "$(yq -r 'select(.kind == "Job" and .metadata.annotations."helm.sh/hook" == "pre-delete") | .metadata.name' \
        "${work}/${mode}-upstream.yaml")" == "vm-operator-cleanup-hook" ]]; then
        echo "ok: the operator's pre-delete cleanup hook is vm-operator-cleanup-hook"
    else
        fail "mode ${mode}: no pre-delete Job vm-operator-cleanup-hook"
    fi
done

if ((failures > 0)); then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "The victoria-metrics chart checks passed"
