#!/usr/bin/env bash

# Checks the grafana chart's alerting.github values, grafana/grafana, for CI, see bin/ci-grafana.sh, which runs it:
# - helm lint, and helm template with alerting.github off and on, checking the upstream chart's values
# - that rendering fails for invalid alerting.github values
# - renders the upstream grafana chart with the HelmRelease's values, then renders each GitHub contact point's payload
#   with Grafana's own alerting library, grafana/payload-test, and compares it with grafana/payload-test/testdata, the
#   payloads pc-dae-gitops/mac-k8s's alert-issues action parses
# - the same with the GitHub App, alerting.github.app: the GithubAccessToken generator and the ExternalSecret, validated
#   with kubeconform against External Secrets Operator's CRDs at ESO_VERSION, the alerts sidecar in the upstream chart,
#   and the payloads from the ExternalSecret's template, rendered as ESO does
# Needs helm, yq, jq, Go and curl, downloads kubeconform KUBECONFORM_VERSION unless KUBECONFORM is set to its path.
# Usage: bin/ci-grafana-alerting.sh
# Version: 1.1

set -euo pipefail

# The External Secrets Operator version the clusters run, whose CRDs the GitHub App's resources are validated against
ESO_VERSION="${ESO_VERSION:-v0.12.1}"
KUBECONFORM_VERSION="${KUBECONFORM_VERSION:-v0.8.0}"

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
expect_failure "no token Secret" "alerting.github.tokenSecret.name must name" --set alerting.github.tokenSecret.name=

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

echo "--- alerting.github.app on"
cat >"${work}/app.yaml" <<'VALUES'
alerting:
  github:
    app:
      enabled: true
      appId: 1234567
      installationId: "987654321"
VALUES
# render_app <output file> [helm arguments]...: the chart with alerting.github on, with the App
function render_app() {
    local out="$1"
    shift
    helm template grafana "${CHART}" --namespace grafana -f "${work}/on.yaml" -f "${work}/app.yaml" "$@" >"${out}"
}
helm lint "${CHART}" -f "${work}/on.yaml" -f "${work}/app.yaml" || fail "helm lint with alerting.github.app on"
render_app "${work}/app-all.yaml" || fail "helm template with alerting.github.app on"
yq 'select(.kind == "HelmRelease") | .spec.values' "${work}/app-all.yaml" >"${work}/app-upstream-values.yaml"
yq 'select(.kind == "GithubAccessToken")' "${work}/app-all.yaml" >"${work}/generator.yaml"
yq 'select(.kind == "ExternalSecret")' "${work}/app-all.yaml" >"${work}/externalsecret.yaml"
av="${work}/app-upstream-values.yaml"
check "no upstream alerting files with the App" '.alerting == null' "${av}"
check "no GITHUB_ALERTS_TOKEN with the App" '.envValueFrom.GITHUB_ALERTS_TOKEN == null' "${av}"
check "the alerts sidecar is on" '.sidecar.alerts.enabled == true' "${av}"
g="${work}/generator.yaml"
check "one generator" '.metadata.name == "grafana-github-alerts" and .metadata.namespace == "grafana"' "${g}"
check "App and installation IDs, as strings, not 1.234567e+06" '.spec.appID == "1234567" and .spec.installID == "987654321"' "${g}"
check "only Contents write" '.spec.permissions == {"contents": "write"}' "${g}"
check "only the configuration repositories" '.spec.repositories == ["aws-eks-voters", "prod-env"]' "${g}"
check "the private key Secret" '.spec.auth.privateKey.secretRef == {"name": "github-alerts-app", "key": "private-key"}' "${g}"
check "github.com needs no url" '.spec | has("url") | not' "${g}"
e="${work}/externalsecret.yaml"
check "refreshed every 30m" '.spec.refreshInterval == "30m"' "${e}"
check "the token from the generator" '.spec.dataFrom == [{"sourceRef": {"generatorRef": {"apiVersion": "generators.external-secrets.io/v1alpha1", "kind": "GithubAccessToken", "name": "grafana-github-alerts"}}}]' "${e}"
check "the target Secret" '.spec.target.name == "grafana-github-alerting" and .spec.target.creationPolicy == "Owner"' "${e}"
check "labelled for the alerts sidecar" '.spec.target.template.metadata.labels == {"grafana_alert": "1"}' "${e}"
check "the provisioning files" '.spec.target.template.data | keys == ["github-contactpoints.yaml", "github-policies.yaml"]' "${e}"
yq '.spec.target.template.data["github-policies.yaml"]' "${e}" >"${work}/app-policies.yaml"
yq '.alerting."policies.yaml"' "${v}" >"${work}/static-policies.yaml"
if ! diff <(yq -o json -P "${work}/static-policies.yaml") <(yq -o json -P "${work}/app-policies.yaml"); then
    fail "the App's policies differ from the static token's"
fi
yq '.spec.target.template.data["github-contactpoints.yaml"]' "${e}" >"${work}/app-contactpoints.yaml"
check "the token from the ExternalSecret's template" \
    '[.contactPoints[].receivers[0].settings.authorization_credentials] == ["{{ .token }}", "{{ .token }}"]' \
    "${work}/app-contactpoints.yaml"

render_app "${work}/ghe.yaml" --set alerting.github.apiUrl=https://ghe.example.com/api/v3/ ||
    fail "helm template with GitHub Enterprise"
check "GitHub Enterprise's API URL" '.[] | select(.kind == "GithubAccessToken") | .spec.url == "https://ghe.example.com/api/v3"' \
    "${work}/ghe.yaml"
render_app "${work}/label.yaml" --set grafana.sidecar.alerts.label=alerts --set grafana.sidecar.alerts.labelValue=github ||
    fail "helm template with the sidecar's label set"
check "the sidecar's own label" '.[] | select(.kind == "ExternalSecret") | .spec.target.template.metadata.labels == {"alerts": "github"}' \
    "${work}/label.yaml"

echo "--- invalid alerting.github.app values fail"
# expect_app_failure <description> <message the failure must contain> <helm --set arguments>...
function expect_app_failure() {
    local description="$1" message="$2"
    shift 2
    if render_app /dev/null "$@" 2>"${work}/error"; then
        fail "${description}: rendering didn't fail"
    elif ! grep -qF "${message}" "${work}/error"; then
        fail "${description}: wrong error: $(cat "${work}/error")"
    fi
}
expect_app_failure "no App ID" "alerting.github.app.appId must be the GitHub App's numeric appId" --set alerting.github.app.appId=
expect_app_failure "installation ID not a number" "alerting.github.app.installationId must be" \
    --set alerting.github.app.installationId=pc-dae-gitops
expect_app_failure "no private key Secret" "alerting.github.app.privateKeySecret must name" \
    --set alerting.github.app.privateKeySecret.name=
expect_app_failure "repositories of two owners" "the repositories must all have the same owner" \
    --set alerting.github.repositories[1].repository=pc-dae/prod-env
expect_app_failure "sidecar only watches ConfigMaps" "grafana.sidecar.alerts.resource is configmap" \
    --set grafana.sidecar.alerts.resource=configmap
expect_app_failure "upstream policies set too" "grafana.alerting.policies.yaml is set" \
    --set 'grafana.alerting.policies\.yaml.apiVersion=1'

echo "--- kubeconform the App's resources against External Secrets Operator ${ESO_VERSION}'s CRDs"
# From its project's release, checked against the release's checksums
if [[ -z "${KUBECONFORM:-}" ]]; then
    case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64 | arm64) arch=arm64 ;; *) arch="$(uname -m)" ;; esac
    url="https://github.com/yannh/kubeconform/releases/download/${KUBECONFORM_VERSION}"
    tarball="kubeconform-linux-${arch}.tar.gz"
    mkdir -p "${work}/kubeconform"
    curl -sSfL -o "${work}/kubeconform/${tarball}" "${url}/${tarball}"
    (cd "${work}/kubeconform" && curl -sSfL "${url}/CHECKSUMS" | grep "  ${tarball}\$" | sha256sum -c --quiet -)
    tar -xzf "${work}/kubeconform/${tarball}" -C "${work}/kubeconform" kubeconform
    KUBECONFORM="${work}/kubeconform/kubeconform"
fi
# Each CRD version's schema as <kind>_<version>.json, as kubeconform's schema location expects. Objects that list
# their properties get additionalProperties: false, so a misspelt field fails, as kubectl's strict validation does
mkdir -p "${work}/schemas"
curl -fsSL "https://raw.githubusercontent.com/external-secrets/external-secrets/${ESO_VERSION}/deploy/crds/bundle.yaml" \
    -o "${work}/eso-crds.yaml"
for crd in externalsecrets.external-secrets.io githubaccesstokens.generators.external-secrets.io; do
    yq -o json "select(.metadata.name == \"${crd}\")" "${work}/eso-crds.yaml" >"${work}/crd.json"
    kind="$(jq -r '.spec.names.kind | ascii_downcase' "${work}/crd.json")"
    for version in $(jq -r '.spec.versions[].name' "${work}/crd.json"); do
        jq --arg v "${version}" '.spec.versions[] | select(.name == $v) | .schema.openAPIV3Schema |
            walk(if type == "object" and has("properties") and (has("additionalProperties") | not)
                    and (has("x-kubernetes-preserve-unknown-fields") | not)
                 then . + {"additionalProperties": false} else . end)' \
            "${work}/crd.json" >"${work}/schemas/${kind}_${version}.json"
    done
done
for kind in externalsecret_v1beta1 githubaccesstoken_v1alpha1; do
    [[ -s "${work}/schemas/${kind}.json" ]] || fail "no ${kind} schema in External Secrets Operator ${ESO_VERSION}'s CRDs"
done
yq 'select(.kind == "GithubAccessToken" or .kind == "ExternalSecret")' "${work}/app-all.yaml" >"${work}/eso.yaml"
"${KUBECONFORM}" -strict -summary -schema-location "${work}/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    "${work}/eso.yaml" || fail "kubeconform the GitHub App's resources"
# A misspelt field fails, so the check isn't vacuous
yq '(select(.kind == "GithubAccessToken") | .spec.installId) = "1"' "${work}/eso.yaml" >"${work}/eso-bad.yaml"
if "${KUBECONFORM}" -strict -schema-location "${work}/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    "${work}/eso-bad.yaml" >/dev/null 2>&1; then
    fail "kubeconform accepted a GithubAccessToken with a misspelt field"
fi

echo "--- Render the upstream chart with the App, and the payloads from the ExternalSecret's template"
helm template grafana "${work}/upstream/${chart}" --namespace grafana -f "${av}" >"${work}/app-upstream.yaml" ||
    fail "helm template upstream with the App"
grafana_pod='.[] | select(.kind == "Deployment") | .spec.template.spec'
check "Grafana has no GITHUB_ALERTS_TOKEN" \
    "[${grafana_pod} | .containers[] | select(.name == \"grafana\") | .env // [] | .[] | select(.name == \"GITHUB_ALERTS_TOKEN\")] == []" \
    "${work}/app-upstream.yaml"
# With no LABEL_VALUE, the sidecar takes any value of the label
check "the alerts sidecar watches Secrets with the ExternalSecret's label, and reloads Grafana's alerting provisioning" \
    "[${grafana_pod} | .containers[] | select(.name == \"grafana-sc-alerts\") | .env | from_entries |
      .LABEL == \"grafana_alert\" and (.LABEL_VALUE // \"1\") == \"1\" and (.RESOURCE | test(\"both|secret\")) and
      .FOLDER == \"/etc/grafana/provisioning/alerting\" and
      .REQ_URL == \"http://localhost:3000/api/admin/provisioning/alerting/reload\"] == [true]" \
    "${work}/app-upstream.yaml"
check "Grafana reads the sidecar's provisioning directory" \
    "[${grafana_pod} | .containers[] | select(.name == \"grafana\") | .volumeMounts[] | select(.name == \"sc-alerts-volume\") | .mountPath] == [\"/etc/grafana/provisioning/alerting\"]" \
    "${work}/app-upstream.yaml"
check "the sidecar may read Secrets" \
    '[.[] | select(.kind == "ClusterRole" or .kind == "Role") | .rules[] | select(.resources | index("secrets")) | .verbs] | flatten | index("watch") != null' \
    "${work}/app-upstream.yaml"
mkdir -p "${work}/app-payloads"
(cd "${ROOT_DIR}/grafana/payload-test" &&
    CONTACT_POINTS="${work}/app-contactpoints.yaml" CONTACT_POINTS_ENGINE=eso PAYLOAD_OUT="${work}/app-payloads" \
        go test -count=1 -v ./...) ||
    fail "grafana/payload-test with the App"
for expected in "${ROOT_DIR}"/grafana/payload-test/testdata/*.json; do
    name="$(basename "${expected}")"
    if [[ ! -f "${work}/app-payloads/${name}" ]]; then
        fail "no rendered payload ${name} with the App"
    elif ! diff <(jq -S . "${expected}") <(jq -S . "${work}/app-payloads/${name}"); then
        fail "the payload ${name} rendered from the ExternalSecret's template differs from grafana/payload-test/testdata/${name}"
    fi
done

if ((failures > 0)); then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "All grafana chart alerting checks passed"
