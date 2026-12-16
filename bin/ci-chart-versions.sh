#!/usr/bin/env bash

# Checks the Helm charts' versions, for CI, see .github/workflows/ci.yaml. A chart's version is its release, published by
# bin/push-chart.sh, so:
# - when a chart's files change, other than its Markdown, its version must be the next patch, minor or major release
#   after the base's
# - each file:// dependency's version must be the version in that chart's Chart.yaml, so a change to a dependency,
#   e.g. otel/cluster/config, also raises the chart that bundles it, e.g. otel/cluster/collector
# Usage: bin/ci-chart-versions.sh <base commit> [<head commit>]
# Version: 1.0

set -euo pipefail

BASE="${1:?usage: ${0} <base commit> [<head commit>]}"
HEAD="${2:-HEAD}"
ROOT="$(git rev-parse --show-toplevel)"
cd "${ROOT}"

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# next_release <base version> <version>: true if version is base's next patch, minor or major release
function next_release() {
    local major minor patch
    IFS=. read -r major minor patch <<<"${1%%-*}"
    [[ "$2" == "${major}.${minor}.$((patch + 1))" || "$2" == "${major}.$((minor + 1)).0" || "$2" == "$((major + 1)).0.0" ]]
}

charts="$(git ls-tree -r --name-only "${HEAD}" | grep -E '(^|/)Chart\.yaml$' || true)"

for chart in ${charts}; do
    dir="$(dirname "${chart}")"
    name="$(git show "${HEAD}:${chart}" | yq '.name')"
    version="$(git show "${HEAD}:${chart}" | yq '.version')"

    # The file:// dependencies' versions match their charts
    while IFS=$'\t' read -r dep_name dep_version dep_repo; do
        [[ -n "${dep_name}" ]] || continue
        dep_dir="$(realpath -m --relative-to="${ROOT}" "${ROOT}/${dir}/${dep_repo#file://}")"
        if ! dep_chart="$(git show "${HEAD}:${dep_dir}/Chart.yaml" 2>/dev/null)"; then
            fail "${chart}: dependency ${dep_name}'s chart ${dep_dir}/Chart.yaml doesn't exist"
            continue
        fi
        actual="$(yq '.version' <<<"${dep_chart}")"
        if [[ "${dep_version}" != "${actual}" ]]; then
            fail "${chart}: dependency ${dep_name} is version ${dep_version}, ${dep_dir}/Chart.yaml is ${actual}"
        fi
    done < <(git show "${HEAD}:${chart}" | yq -r '.dependencies[]? | select(.repository | test("^file://")) | [.name, .version, .repository] | @tsv')

    # The version is raised when the chart changes
    if [[ "${BASE}" =~ ^0+$ ]] || ! git cat-file -e "${BASE}^{commit}" 2>/dev/null; then
        continue
    fi
    if ! base_chart="$(git show "${BASE}:${chart}" 2>/dev/null)"; then
        echo "${name} ${version}: new chart"
        continue
    fi
    changed="$(git diff --name-only "${BASE}" "${HEAD}" -- "${dir}" | grep -v '\.md$' || true)"
    [[ -n "${changed}" ]] || continue
    base_version="$(yq '.version' <<<"${base_chart}")"
    if next_release "${base_version}" "${version}"; then
        echo "${name}: ${base_version} -> ${version}"
    else
        fail "${chart}: ${name}'s files changed, its version ${version} must be the next patch, minor or major release after ${base_version}"
    fi
done

if ((failures > 0)); then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "Chart versions are consistent"
