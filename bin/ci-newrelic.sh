#!/usr/bin/env bash

# Checks the New Relic Terraform, newrelic/terraform, and its tofu-controller manifests, newrelic/flux, for CI:
# - tofu fmt, init and validate, and tofu test, which plans and applies it with a mocked New Relic provider and checks
#   the alert conditions, policies, dashboards and GitHub workflows the variables make, and the validations
# - renders the GitHub webhook's payload template, templates/github-payload.hbs, with Handlebars and New Relic's
#   helpers, and checks it is the repository_dispatch event pc-dae-gitops/mac-k8s's alert-issues action reads
# - renders newrelic/flux with kubectl kustomize, substitutes the variables the <app>-infra Kustomization does, and
#   validates them with kubeconform against tofu-controller's and External Secrets Operator's CRDs, and checks that its
#   alerts.appLogs runbooks link to headings in newrelic/terraform/README.md
# OpenTofu is TOFU_VERSION, the version tofu-controller TOFU_CONTROLLER_VERSION's runner image has.
# Needs curl, jq, yq, kubectl, Node.js with npm and Python 3. Downloads OpenTofu and kubeconform unless TOFU and
# KUBECONFORM are set to their paths.
# Usage: bin/ci-newrelic.sh
# Version: 1.2

set -euo pipefail

TOFU_VERSION="${TOFU_VERSION:-1.12.1}"
# The tofu-controller chart the local cluster runs, pc-dae-gitops/mac-k8s local-cluster/targets/tofu-controller
TOFU_CONTROLLER_VERSION="${TOFU_CONTROLLER_VERSION:-0.16.5}"
ESO_VERSION="${ESO_VERSION:-v0.12.1}"
KUBECONFORM_VERSION="${KUBECONFORM_VERSION:-v0.8.0}"

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
TF_DIR="${ROOT_DIR}/newrelic/terraform"
FLUX_DIR="${ROOT_DIR}/newrelic/flux"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64 | arm64) arch=arm64 ;; *) arch="$(uname -m)" ;; esac

# From its project's release, checked against the release's checksums
if [[ -z "${TOFU:-}" ]]; then
    url="https://github.com/opentofu/opentofu/releases/download/v${TOFU_VERSION}"
    zip="tofu_${TOFU_VERSION}_linux_${arch}.zip"
    mkdir -p "${work}/tofu"
    curl -sSfL -o "${work}/tofu/${zip}" "${url}/${zip}"
    (cd "${work}/tofu" && curl -sSfL "${url}/tofu_${TOFU_VERSION}_SHA256SUMS" | grep "  ${zip}\$" | sha256sum -c --quiet -)
    python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extract("tofu", sys.argv[2])' "${work}/tofu/${zip}" "${work}/tofu"
    chmod +x "${work}/tofu/tofu"
    TOFU="${work}/tofu/tofu"
fi

echo "--- tofu fmt, validate and test, OpenTofu $("${TOFU}" version -json | jq -r .terraform_version)"
# A copy, so init's .terraform and lock file don't land in the checkout
cp -r "${TF_DIR}" "${work}/terraform"
rm -rf "${work}/terraform/.terraform" "${work}/terraform/.terraform.lock.hcl" "${work}/terraform/tests/payload/node_modules"
"${TOFU}" -chdir="${work}/terraform" fmt -check -recursive -diff
"${TOFU}" -chdir="${work}/terraform" init -backend=false -input=false -no-color >/dev/null
"${TOFU}" -chdir="${work}/terraform" validate -no-color
"${TOFU}" -chdir="${work}/terraform" test -no-color

echo "--- render the GitHub webhook payload as New Relic does"
(cd "${work}/terraform/tests/payload" && npm ci --no-audit --no-fund --silent && npm test --silent)

echo "--- kubeconform newrelic/flux against tofu-controller ${TOFU_CONTROLLER_VERSION}'s and External Secrets Operator ${ESO_VERSION}'s CRDs"
if [[ -z "${KUBECONFORM:-}" ]]; then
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
    -o "${work}/crds.yaml"
curl -fsSL "https://raw.githubusercontent.com/flux-iac/tofu-controller/v${TOFU_CONTROLLER_VERSION}/charts/tofu-controller/crds/crds.yaml" \
    >>"${work}/crds.yaml"
for crd in externalsecrets.external-secrets.io terraforms.infra.contrib.fluxcd.io; do
    yq -o json "select(.metadata.name == \"${crd}\")" "${work}/crds.yaml" >"${work}/crd.json"
    kind="$(jq -r '.spec.names.kind | ascii_downcase' "${work}/crd.json")"
    for version in $(jq -r '.spec.versions[].name' "${work}/crd.json"); do
        jq --arg v "${version}" '.spec.versions[] | select(.name == $v) | .schema.openAPIV3Schema |
            walk(if type == "object" and has("properties") and (has("additionalProperties") | not)
                    and (has("x-kubernetes-preserve-unknown-fields") | not)
                 then . + {"additionalProperties": false} else . end)' \
            "${work}/crd.json" >"${work}/schemas/${kind}_${version}.json"
    done
done
# The variables the <app>-infra Kustomization substitutes, appName, and cluster-config's GitHubOrg and GitHubRepo, and
# the defaults of vaultSecretsPrefix, newrelicSources and newrelicSynthetic. The single quotes keep them literal, for sed
# and grep
# shellcheck disable=SC2016
kubectl kustomize "${FLUX_DIR}" |
    sed -e 's/\${appName}/newrelic/g' -e 's/\${GitHubOrg}/pc-dae-gitops/g' -e 's/\${GitHubRepo}/aws-eks-voters/g' \
        -e 's/\${vaultSecretsPrefix:=}//g' -e 's/\${newrelicSources:=\(\[[^]]*\]\)}/\1/g' \
        -e 's/\${newrelicSynthetic:=\([a-z]*\)}/\1/g' >"${work}/flux.yaml"
# shellcheck disable=SC2016
if grep -n '\${' "${work}/flux.yaml"; then
    echo "FAIL: newrelic/flux uses a variable the <app>-infra Kustomization doesn't substitute" >&2
    exit 1
fi
"${KUBECONFORM}" -strict -summary -schema-location "${work}/schemas/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}.json" \
    "${work}/flux.yaml"
# The Terraform object's path and vars must match the module
yq -e 'select(.kind == "Terraform") | .spec.path == "./newrelic/terraform"' "${work}/flux.yaml" >/dev/null
# The defaults of the cluster-config settings it substitutes: the nr-agent source, without the synthetic prober's
[[ "$(yq -o json -I0 'select(.kind == "Terraform") | .spec.vars[] | select(.name == "sources") | .value' "${work}/flux.yaml")" == '["nr-agent"]' ]] || {
    echo "FAIL: the Terraform object's sources default isn't [nr-agent]" >&2
    exit 1
}
[[ "$(yq 'select(.kind == "Terraform") | .spec.vars[] | select(.name == "synthetic") | .value | tag + " " + tostring' "${work}/flux.yaml")" == "!!bool false" ]] || {
    echo "FAIL: the Terraform object's synthetic default isn't false" >&2
    exit 1
}
for name in $(yq 'select(.kind == "Terraform") | .spec.vars[].name' "${work}/flux.yaml"); do
    grep -q "^variable \"${name}\"" "${TF_DIR}/variables.tf" || {
        echo "FAIL: the Terraform object sets ${name}, which newrelic/terraform/variables.tf doesn't declare" >&2
        exit 1
    }
done

# Each alerts.appLogs runbook that links to the Terraform's README must link to one of its headings, GitHub's anchor:
# lower case, without punctuation but hyphens and underscores, spaces as hyphens
anchors="$(grep -E '^#+ ' "${TF_DIR}/README.md" | sed -E 's/^#+ //' | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9 _-]//g; s/ /-/g')"
for runbook in $(yq 'select(.kind == "Terraform") | .spec.vars[] | select(.name == "alerts") | .value.appLogs[].runbook // ""' "${work}/flux.yaml"); do
    [[ "${runbook}" == */newrelic/terraform/README.md#* ]] || continue
    grep -qxF "${runbook##*#}" <<<"${anchors}" || {
        echo "FAIL: the alerts.appLogs runbook ${runbook} links to no heading in newrelic/terraform/README.md" >&2
        exit 1
    }
done

echo "PASS: newrelic/terraform and newrelic/flux"
