#!/usr/bin/env bash

# Checks the grafana chart's alerting.github values, grafana/grafana, for CI, see bin/ci-grafana.sh, which runs it:
# - helm lint, and helm template with alerting.github off and on, checking the upstream chart's values
# - that rendering fails for invalid alerting.github values
# - renders the upstream grafana chart with the HelmRelease's values, then renders each GitHub contact point's payload
#   with Grafana's own alerting library, grafana/payload-test, and compares it with grafana/payload-test/testdata, the
#   payloads pc-dae-gitops/mac-k8s's alert-issues action parses
# Needs helm, yq, jq and Go.
# Usage: bin/ci-grafana-alerting.sh
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHART="${ROOT_DIR}/grafana/grafana"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# check <description> <jq expression that is true> <YAML file>, with all its documents in an array when it has several
function check() {
    if ! yq -o json "$3" | jq -s -e "if length == 1 then .[0] else . end | $2" >/dev/null; then
        fail "$1: $2"
    fi
}

cat >"${work}/on.yaml" <<'VALUES'
alerting:
  github:
    enabled: true
    tokenSecret:
      name: alerts-token
      key: pat
    repositories:
      - name: aws-eks-voters
        repository: pc-dae-gitops/aws-eks-voters
        clusters: [voters]
      - name: prod-env
        repository: pc-dae-gitops/prod-env
        clusters: [prod-a, prod.b]
        clusterRegex: prod-.*
    default: prod-env
VALUES

echo "--- helm lint"
helm dependency build "${CHART}" >/dev/null
helm lint "${CHART}" || fail "helm lint"
helm lint "${CHART}" -f "${work}/on.yaml" || fail "helm lint with alerting.github on"

echo "--- alerting.github off"
helm template grafana "${CHART}" >"${work}/off-all.yaml" || fail "helm template"
yq 'select(.kind == "HelmRelease") | .spec.values' "${work}/off-all.yaml" >"${work}/off.yaml"
check "no alerting when off" '.alerting == null' "${work}/off.yaml"
check "no GITHUB_ALERTS_TOKEN when off" '.envValueFrom.GITHUB_ALERTS_TOKEN == null' "${work}/off.yaml"

echo "--- alerting.github on"
helm template grafana "${CHART}" -f "${work}/on.yaml" >"${work}/on-all.yaml" || fail "helm template with alerting.github on"
yq 'select(.kind == "HelmRelease") | .spec.values' "${work}/on-all.yaml" >"${work}/upstream-values.yaml"
v="${work}/upstream-values.yaml"
cp="(.alerting.\"contactpoints.yaml\")"
pol="(.alerting.\"policies.yaml\".policies[0])"
check "two contact points" "${cp}.contactPoints | length == 2" "${v}"
check "contact point names" "[${cp}.contactPoints[].name] == [\"github-aws-eks-voters\", \"github-prod-env\"]" "${v}"
check "contact point uids" "[${cp}.contactPoints[].receivers[0].uid] == [\"github-aws-eks-voters\", \"github-prod-env\"]" "${v}"
check "contact point urls" "[${cp}.contactPoints[].receivers[0].settings.url] == [\"https://api.github.com/repos/pc-dae-gitops/aws-eks-voters/dispatches\", \"https://api.github.com/repos/pc-dae-gitops/prod-env/dispatches\"]" "${v}"
check "token from the environment" "[${cp}.contactPoints[].receivers[0].settings.authorization_credentials] == [\"\$GITHUB_ALERTS_TOKEN\", \"\$GITHUB_ALERTS_TOKEN\"]" "${v}"
check "default receiver" "${pol}.receiver == \"github-prod-env\"" "${v}"
check "group_by" "${pol}.group_by == [\"cluster\", \"alertname\", \"namespace\"]" "${v}"
check "timings" "${pol}.group_wait == \"1m\" and ${pol}.group_interval == \"5m\" and ${pol}.repeat_interval == \"4h\"" "${v}"
check "a route per repository and matcher" "[${pol}.routes[].receiver] == [\"github-aws-eks-voters\", \"github-prod-env\", \"github-prod-env\"]" "${v}"
check "route matchers" "[${pol}.routes[].object_matchers[0][2]] == [\"voters\", \"prod-a|prod\\\\.b\", \"prod-.*\"]" "${v}"
check "GITHUB_ALERTS_TOKEN from the secret" '.envValueFrom.GITHUB_ALERTS_TOKEN.secretKeyRef == {"name": "alerts-token", "key": "pat"}' "${v}"

echo "--- invalid alerting.github values fail"
# expect_failure <description> <message the failure must contain> <helm --set arguments>...
function expect_failure() {
    local description="$1" message="$2"
    shift 2
    if helm template grafana "${CHART}" -f "${work}/on.yaml" "$@" >/dev/null 2>"${work}/error"; then
        fail "${description}: rendering didn't fail"
    elif ! grep -qF "${message}" "${work}/error"; then
        fail "${description}: wrong error: $(cat "${work}/error")"
    fi
}
expect_failure "default not a repository" "alerting.github.default is other" --set alerting.github.default=other
expect_failure "groupBy without cluster" "alerting.github.groupBy must include cluster" \
    --set 'alerting.github.groupBy={alertname}'
expect_failure "no repositories" "alerting.github.repositories must list" --set 'alerting.github.repositories=null'
expect_failure "duplicate names" "two entries named aws-eks-voters" --set alerting.github.repositories[1].name=aws-eks-voters
expect_failure "bad repository" "repository must be <owner>/<repo>" --set alerting.github.repositories[0].repository=voters
expect_failure "upstream contact points set too" "grafana.alerting.contactpoints.yaml is set" \
    --set 'grafana.alerting.contactpoints\.yaml.apiVersion=1'

echo "--- Render the upstream chart and the payloads with Grafana's alerting library"
chart="$(yq '.upstream.grafana.chart' "${CHART}/values.yaml")"
version="$(yq '.upstream.grafana.version' "${CHART}/values.yaml")"
repository="$(yq '.upstream.grafana.repository' "${CHART}/values.yaml")"
helm pull "${chart}" --repo "${repository}" --version "${version}" --untar --untardir "${work}/upstream"
helm template grafana "${work}/upstream/${chart}" -f "${v}" >"${work}/upstream.yaml" || fail "helm template upstream"
yq 'select(.kind == "ConfigMap" and .metadata.name == "grafana") | .data["contactpoints.yaml"]' \
    "${work}/upstream.yaml" >"${work}/contactpoints.yaml"
check "Grafana gets GITHUB_ALERTS_TOKEN" \
    '[.[] | select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "grafana") | .env[] | select(.name == "GITHUB_ALERTS_TOKEN") | .valueFrom.secretKeyRef.name] == ["alerts-token"]' \
    "${work}/upstream.yaml"
mkdir -p "${work}/payloads"
(cd "${ROOT_DIR}/grafana/payload-test" &&
    CONTACT_POINTS="${work}/contactpoints.yaml" PAYLOAD_OUT="${work}/payloads" go test -count=1 -v ./...) ||
    fail "grafana/payload-test"
for expected in "${ROOT_DIR}"/grafana/payload-test/testdata/*.json; do
    name="$(basename "${expected}")"
    if [[ ! -f "${work}/payloads/${name}" ]]; then
        fail "no rendered payload ${name}"
    elif ! diff <(jq -S . "${expected}") <(jq -S . "${work}/payloads/${name}"); then
        fail "the rendered payload ${name} differs from grafana/payload-test/testdata/${name}"
    fi
done

if ((failures > 0)); then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "All grafana chart alerting checks passed"
