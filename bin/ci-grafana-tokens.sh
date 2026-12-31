#!/usr/bin/env bash

# Checks the grafana chart's serviceAccountTokens, for CI, see bin/ci-grafana.sh, which runs it:
# - helm template with it off renders nothing new, with it on the ServiceAccount, Role, RoleBinding, ConfigMap, CronJob,
#   hook Job and a PushSecret per account with a remoteKey, a hook the release doesn't wait for, the pre-delete Job
#   that deletes those PushSecrets on uninstall, with delete on them only, only when there are any, and rendering fails
#   for invalid values
# - kubeconform: the Kubernetes objects against Kubernetes' schemas, the PushSecret against External Secrets
#   Operator's CRDs at ESO_VERSION
# - end to end: runs files/service-account-tokens.py, the script the Jobs run, against Grafana GRAFANA_VERSION, the
#   chart's appVersion, and a stub Kubernetes API holding the Secrets. It waits for Grafana while Grafana starts,
#   creates the service account and its token, leaves a working token alone, replaces an invalid, revoked or another
#   account's token and deletes the old ones, changes the role, gives up, or exits 0 as the hook, when Grafana isn't
#   ready, and never prints a token
# - the script's DELETE_PUSHSECRETS mode, the pre-delete hook, against a stub Kubernetes API: one DELETE per PushSecret,
#   and exit 0 when one is already gone, or the API fails, refuses or can't be reached, or its input is invalid
# Needs helm, yq, jq, curl and Python 3, downloads kubeconform KUBECONFORM_VERSION unless KUBECONFORM is set to its
# path, and Grafana.
# Usage: bin/ci-grafana-tokens.sh, KEEP_WORK=1 keeps its work directory, with Grafana's and the script's logs
# Version: 1.1

set -euo pipefail

ESO_VERSION="${ESO_VERSION:-v0.12.1}"
KUBECONFORM_VERSION="${KUBECONFORM_VERSION:-v0.8.0}"

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHART="${ROOT_DIR}/grafana/grafana"
SCRIPT="${CHART}/files/service-account-tokens.py"
GRAFANA_VERSION="${GRAFANA_VERSION:-$(yq '.appVersion' "${CHART}/Chart.yaml")}"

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

# check <description> <jq expression that is true> <YAML file>, its documents in an array
function check() {
    if yq -o json "$3" | jq -s -e "$2" >/dev/null; then
        echo "ok: $1"
    else
        fail "$1: $2"
    fi
}

cat >"${work}/on.yaml" <<'VALUES'
clusterType: k8s
grafana:
  admin:
    existingSecret: grafana-admin
serviceAccountTokens:
  enabled: true
  accounts:
    - name: claude-agent
      secretName: claude-grafana-viewer-token
      secretKey: GRAFANA_SERVICE_ACCOUNT_TOKEN
      remoteKey: apps/grafana/claude-grafana-viewer-token
    - name: dashboards-editor
      role: Editor
      secretName: grafana-editor-token
      secretKey: token
      secondsToLive: 86400
VALUES

echo "--- serviceAccountTokens off"
helm dependency build "${CHART}" >/dev/null
helm lint "${CHART}" -f "${work}/on.yaml" || fail "helm lint with serviceAccountTokens on"
helm template grafana "${CHART}" --namespace grafana --set clusterType=k8s >"${work}/off.yaml"
check "nothing rendered when off" \
    '[.[] | select(.metadata.labels."app.kubernetes.io/component" == "service-account-tokens" or .kind == "PushSecret")] == []' \
    "${work}/off.yaml"

echo "--- serviceAccountTokens on"
helm template grafana "${CHART}" --namespace grafana -f "${work}/on.yaml" >"${work}/on-all.yaml"
yq 'select(.metadata.labels."app.kubernetes.io/component" == "service-account-tokens")' "${work}/on-all.yaml" >"${work}/tokens.yaml"
t="${work}/tokens.yaml"
check "the objects" '[.[] | "\(.kind)/\(.metadata.name)"] | sort == ["ConfigMap/grafana-sa-tokens", "CronJob/grafana-sa-tokens", "Job/grafana-sa-tokens-cleanup", "Job/grafana-sa-tokens-hook", "PushSecret/claude-grafana-viewer-token", "Role/grafana-sa-tokens", "RoleBinding/grafana-sa-tokens", "ServiceAccount/grafana-sa-tokens"]' "${t}"
check "the ConfigMap holds the script" "[.[] | select(.kind == \"ConfigMap\") | .data[\"service-account-tokens.py\"]] == [$(jq -Rs . "${SCRIPT}")]" "${t}"
check "the Role only gets, updates and patches the accounts' Secrets, and deletes only the pushed accounts' PushSecrets" \
    '[.[] | select(.kind == "Role") | .rules[]] == [{"apiGroups": [""], "resources": ["secrets"], "verbs": ["create"]}, {"apiGroups": [""], "resources": ["secrets"], "resourceNames": ["claude-grafana-viewer-token", "grafana-editor-token"], "verbs": ["get", "update", "patch"]}, {"apiGroups": ["external-secrets.io"], "resources": ["pushsecrets"], "resourceNames": ["claude-grafana-viewer-token"], "verbs": ["delete"]}]' "${t}"
job='(.[] | select(.kind == "Job" and .metadata.name == "grafana-sa-tokens-hook") | .spec.template.spec)'
cleanup='(.[] | select(.kind == "Job" and .metadata.name == "grafana-sa-tokens-cleanup"))'
cron='(.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec)'
env='(.containers[0].env | map({(.name): (.value // .valueFrom)}) | add)'
check "the hook runs after install and upgrade" \
    '.[] | select(.kind == "Job" and .metadata.name == "grafana-sa-tokens-hook") | .metadata.annotations == {"helm.sh/hook": "post-install,post-upgrade", "helm.sh/hook-delete-policy": "before-hook-creation,hook-succeeded"}' "${t}"
check "the hook is best effort and waits 120s" "${job} | ${env} | .BEST_EFFORT == \"true\" and .WAIT_SECONDS == \"120\"" "${t}"
check "the CronJob isn't best effort and waits 300s" "${cron} | ${env} | .BEST_EFFORT == null and .WAIT_SECONDS == \"300\"" "${t}"
check "the CronJob runs every 30 minutes, one at a time" '.[] | select(.kind == "CronJob") | .spec.schedule == "*/30 * * * *" and .spec.concurrencyPolicy == "Forbid"' "${t}"
check "Grafana's URL and the admin Secret" \
    "${cron} | ${env} | .GRAFANA_URL == \"http://grafana.grafana.svc:80\" and .GRAFANA_ADMIN_USER.secretKeyRef == {\"name\": \"grafana-admin\", \"key\": \"admin-user\", \"optional\": true} and .GRAFANA_ADMIN_PASSWORD.secretKeyRef == {\"name\": \"grafana-admin\", \"key\": \"admin-password\", \"optional\": true}" "${t}"
check "the accounts, with their default role" \
    "${cron} | ${env} | .ACCOUNTS | fromjson == [{\"name\": \"claude-agent\", \"role\": \"Viewer\", \"secretName\": \"claude-grafana-viewer-token\", \"secretKey\": \"GRAFANA_SERVICE_ACCOUNT_TOKEN\", \"secondsToLive\": 0}, {\"name\": \"dashboards-editor\", \"role\": \"Editor\", \"secretName\": \"grafana-editor-token\", \"secretKey\": \"token\", \"secondsToLive\": 86400}]" "${t}"
# Issue #75: Helm doesn't delete hooks on uninstall, so a pre-delete Job deletes the PushSecrets, best effort
check "the cleanup Job is a pre-delete hook" \
    "${cleanup} | .metadata.annotations == {\"helm.sh/hook\": \"pre-delete\", \"helm.sh/hook-delete-policy\": \"before-hook-creation,hook-succeeded\"}" "${t}"
check "the cleanup Job doesn't retry, and gives up after 120s" \
    "${cleanup} | .spec.backoffLimit == 0 and .spec.activeDeadlineSeconds == 120" "${t}"
check "the cleanup Job only deletes the pushed accounts' PushSecrets, and needs nothing from Grafana" \
    "${cleanup} | .spec.template.spec | ${env} == {\"NAMESPACE\": {\"fieldRef\": {\"fieldPath\": \"metadata.namespace\"}}, \"DELETE_PUSHSECRETS\": \"[\\\"claude-grafana-viewer-token\\\"]\"}" "${t}"
check "the pods run as non-root with the script's ServiceAccount" \
    "[${job}, ${cron}, (${cleanup} | .spec.template.spec)] | all(.serviceAccountName == \"grafana-sa-tokens\" and .securityContext.runAsNonRoot and .containers[0].securityContext.readOnlyRootFilesystem and .containers[0].command == [\"python3\", \"-I\", \"/scripts/service-account-tokens.py\"])" "${t}"
check "only the account with a remoteKey is pushed to Vault" \
    '[.[] | select(.kind == "PushSecret") | .spec] == [{"refreshInterval": "5m", "updatePolicy": "Replace", "deletionPolicy": "None", "secretStoreRefs": [{"name": "vault", "kind": "SecretStore"}], "selector": {"secret": {"name": "claude-grafana-viewer-token"}}, "data": [{"match": {"secretKey": "GRAFANA_SERVICE_ACCOUNT_TOKEN", "remoteRef": {"remoteKey": "apps/grafana/claude-grafana-viewer-token", "property": "GRAFANA_SERVICE_ACCOUNT_TOKEN"}}}]}]' "${t}"
# A PushSecret Vault refuses stays Errored, which kstatus reads as InProgress, so the release mustn't wait for it, see
# issue #65: each one is a hook, which Helm treats as ready once it's created, with the release's ownership annotations
check "the PushSecrets are post-install and post-upgrade hooks the release doesn't wait for" \
    '[.[] | select(.kind == "PushSecret") | .metadata.annotations] == [{"helm.sh/hook": "post-install,post-upgrade", "helm.sh/hook-delete-policy": "before-hook-creation", "meta.helm.sh/release-name": "grafana", "meta.helm.sh/release-namespace": "grafana"}]' "${t}"
check "no PushSecret anywhere in the chart is a release object" \
    '[.[] | select(.kind == "PushSecret" and (.metadata.annotations."helm.sh/hook" // "") == "")] == []' "${work}/on-all.yaml"
helm template grafana "${CHART}" --namespace grafana -f "${work}/on.yaml" --set 'serviceAccountTokens.accounts[0].remoteKey=' |
    yq 'select(.metadata.labels."app.kubernetes.io/component" == "service-account-tokens")' >"${work}/no-push.yaml"
check "no remoteKey: no PushSecret, no cleanup Job and no delete in the Role" \
    '([.[] | select(.kind == "PushSecret" or .metadata.name == "grafana-sa-tokens-cleanup")] == []) and ([.[] | select(.kind == "Role") | .rules[] | select(.verbs | index("delete"))] == [])' \
    "${work}/no-push.yaml"
helm template grafana "${CHART}" --namespace grafana -f "${work}/on.yaml" --set grafana.admin.existingSecret= \
    --set global.corp.mirrorRegistry=mirror.example.com --set global.corp.imagePullSecretName=pull |
    yq 'select(.kind == "CronJob")' >"${work}/corp.yaml"
check "the upstream chart's admin Secret, grafana, without existingSecret" \
    "${cron} | ${env} | .GRAFANA_ADMIN_USER.secretKeyRef.name == \"grafana\"" "${work}/corp.yaml"
check "the image from the mirror, with the pull secret" \
    "${cron} | .containers[0].image == \"mirror.example.com/library/python:$(yq '.serviceAccountTokens.image' "${CHART}/values.yaml" | sed 's/.*python://')\" and .imagePullSecrets == [{\"name\": \"pull\"}]" "${work}/corp.yaml"

echo "--- invalid serviceAccountTokens values fail"
# expect_failure <description> <message the failure must contain> <helm --set arguments>...
function expect_failure() {
    local description="$1" message="$2"
    shift 2
    if helm template grafana "${CHART}" -f "${work}/on.yaml" "$@" >/dev/null 2>"${work}/error"; then
        fail "${description}: rendering didn't fail"
    elif ! grep -qF "${message}" "${work}/error"; then
        fail "${description}: wrong error: $(cat "${work}/error")"
    else
        echo "ok: ${description} fails"
    fi
}
expect_failure "no accounts" "serviceAccountTokens.accounts must list" --set 'serviceAccountTokens.accounts=null'
expect_failure "no secretName" "needs a name, a secretName and a secretKey" --set serviceAccountTokens.accounts[0].secretName=
expect_failure "a bad role" "role must be Viewer, Editor, Admin or None" --set serviceAccountTokens.accounts[0].role=Owner
expect_failure "duplicate names" "two entries named claude-agent" --set serviceAccountTokens.accounts[1].name=claude-agent
expect_failure "duplicate Secrets" "two entries with secretName grafana-editor-token" \
    --set serviceAccountTokens.accounts[0].secretName=grafana-editor-token
expect_failure "a bad Secret name" "secretName must be a Kubernetes Secret name" --set serviceAccountTokens.accounts[0].secretName=Bad_Name
expect_failure "no SecretStore" "serviceAccountTokens.secretStoreName must name" --set serviceAccountTokens.secretStoreName=

echo "--- kubeconform against Kubernetes' schemas and External Secrets Operator ${ESO_VERSION}'s CRDs"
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
# The PushSecret CRD's schema, objects that list their properties get additionalProperties: false, so a misspelt
# field fails, as kubectl's strict validation does
mkdir -p "${work}/schemas"
curl -fsSL "https://raw.githubusercontent.com/external-secrets/external-secrets/${ESO_VERSION}/deploy/crds/bundle.yaml" \
    -o "${work}/eso-crds.yaml"
yq -o json 'select(.metadata.name == "pushsecrets.external-secrets.io")' "${work}/eso-crds.yaml" >"${work}/crd.json"
jq '.spec.versions[] | select(.name == "v1alpha1") | .schema.openAPIV3Schema |
    walk(if type == "object" and has("properties") and (has("additionalProperties") | not)
            and (has("x-kubernetes-preserve-unknown-fields") | not)
         then . + {"additionalProperties": false} else . end)' \
    "${work}/crd.json" >"${work}/schemas/pushsecret_v1alpha1.json"
[[ -s "${work}/schemas/pushsecret_v1alpha1.json" ]] || fail "no PushSecret v1alpha1 schema in External Secrets Operator ${ESO_VERSION}'s CRDs"
locations=(-schema-location default -schema-location "${work}/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json")
"${KUBECONFORM}" -strict -summary "${locations[@]}" "${t}" || fail "kubeconform the serviceAccountTokens objects"
yq '(select(.kind == "PushSecret") | .spec.selector.secret.nmae) = "x"' "${t}" >"${work}/bad.yaml"
if "${KUBECONFORM}" -strict "${locations[@]}" "${work}/bad.yaml" >/dev/null 2>&1; then
    fail "kubeconform accepted a PushSecret with a misspelt field"
fi

python3 -I -m py_compile "${SCRIPT}" || fail "the script doesn't compile"

echo "--- files/service-account-tokens.py's DELETE_PUSHSECRETS mode, the pre-delete hook, against a stub Kubernetes API"
# The stub: the PushSecrets of namespace grafana in pushsecrets.json, each name to the status a DELETE replies with,
# 200 deletes it, and every request it gets in requests.log. It only accepts the ServiceAccount token in kube-token
delete_port=18444
cat >"${work}/delete_stub.py" <<'STUB'
import json, pathlib, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

state, requests = pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
prefix = "/apis/external-secrets.io/v1alpha1/namespaces/grafana/pushsecrets/"

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status):
        raw = json.dumps({"kind": "Status", "code": status}).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def handle_any(self):
        with requests.open("a") as f:
            f.write(f"{self.command} {self.path}\n")
        if self.headers.get("Authorization") != "Bearer test-sa-token":
            return self.reply(401)
        if self.command != "DELETE" or not self.path.startswith(prefix):
            return self.reply(404)
        name = self.path[len(prefix):]
        pushsecrets = json.loads(state.read_text())
        status = pushsecrets.get(name, 404)
        if status == 200:
            del pushsecrets[name]
            state.write_text(json.dumps(pushsecrets))
        return self.reply(status)

    do_GET = do_POST = do_PATCH = do_DELETE = handle_any

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
STUB
echo -n test-sa-token >"${work}/kube-token"
echo '{"claude-grafana-viewer-token": 200, "broken": 500}' >"${work}/pushsecrets.json"
: >"${work}/requests.log"
python3 -I "${work}/delete_stub.py" "${delete_port}" "${work}/pushsecrets.json" "${work}/requests.log" &
pids+=("$!")
for _ in $(seq 50); do
    curl -s -o /dev/null -H 'Authorization: Bearer ready' "http://127.0.0.1:${delete_port}/ready" && break
    sleep 0.1
done
: >"${work}/requests.log"
delete_run=0
# delete_script <DELETE_PUSHSECRETS> <environment>..., it must exit 0, its output in ${work}/delete-<n>.log
function delete_script() {
    local names="$1" code=0
    shift
    delete_run=$((delete_run + 1))
    env -i PATH="${PATH}" NAMESPACE=grafana DELETE_PUSHSECRETS="${names}" KUBERNETES_API="http://127.0.0.1:${delete_port}" \
        KUBERNETES_TOKEN_FILE="${work}/kube-token" KUBERNETES_CA_FILE= "$@" \
        python3 -I "${SCRIPT}" >"${work}/delete-${delete_run}.log" 2>&1 || code=$?
    if [[ "${code}" != 0 ]]; then
        fail "delete run ${delete_run}: exited ${code}, not 0"
        cat "${work}/delete-${delete_run}.log" >&2
    fi
}
# delete_log_has <description> <text the last run's output contains>
function delete_log_has() {
    if grep -qF "$2" "${work}/delete-${delete_run}.log"; then
        echo "ok: $1"
    else
        fail "$1: no '$2' in: $(cat "${work}/delete-${delete_run}.log")"
    fi
}
delete_script '["claude-grafana-viewer-token", "gone", "broken"]'
delete_log_has "it deletes a PushSecret" "PushSecret claude-grafana-viewer-token: deleted"
delete_log_has "a PushSecret already gone, a 404, is fine" "PushSecret gone: already gone"
delete_log_has "a 500 leaves the PushSecret, and it carries on" "PushSecret broken: couldn't delete it, leaving it: DELETE"
prefix="DELETE /apis/external-secrets.io/v1alpha1/namespaces/grafana/pushsecrets"
if [[ "$(cat "${work}/requests.log")" == "${prefix}/claude-grafana-viewer-token"$'\n'"${prefix}/gone"$'\n'"${prefix}/broken" ]]; then
    echo "ok: one DELETE per PushSecret, and nothing else"
else
    fail "the requests: $(cat "${work}/requests.log")"
fi
if [[ "$(jq -c . "${work}/pushsecrets.json")" == '{"broken":500}' ]]; then
    echo "ok: the deleted PushSecret is gone"
else
    fail "the PushSecrets left: $(cat "${work}/pushsecrets.json")"
fi
echo -n wrong >"${work}/kube-token"
delete_script '["broken"]'
delete_log_has "a refused token, a 401, leaves it, and exits 0" "HTTP 401"
echo -n test-sa-token >"${work}/kube-token"
delete_script '["broken"]' KUBERNETES_API=http://127.0.0.1:1
delete_log_has "an unreachable API leaves it, and exits 0" "PushSecret broken: couldn't delete it, leaving it"
delete_script 'not json'
delete_log_has "invalid input leaves them, and exits 0" "Can't delete the PushSecrets, leaving them"
delete_script '["broken"]' KUBERNETES_TOKEN_FILE="${work}/no-such-file"
delete_log_has "no ServiceAccount token leaves it, and exits 0" "PushSecret broken: couldn't delete it, leaving it"

echo "--- files/service-account-tokens.py against Grafana ${GRAFANA_VERSION} and a stub Kubernetes API"
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64 | arm64) arch=arm64 ;; *) arch="$(uname -m)" ;; esac
curl -sSfL -o "${work}/grafana.tar.gz" "https://dl.grafana.com/oss/release/grafana-${GRAFANA_VERSION}.linux-${arch}.tar.gz"
echo "$(curl -sSfL "https://dl.grafana.com/oss/release/grafana-${GRAFANA_VERSION}.linux-${arch}.tar.gz.sha256")  ${work}/grafana.tar.gz" |
    sha256sum -c --quiet
mkdir -p "${work}/grafana" "${work}/grafana-data"
tar -xzf "${work}/grafana.tar.gz" -C "${work}/grafana" --strip-components=1

# The stub Kubernetes API: the Secrets of namespace grafana, in secrets.json, which the checks read and change. It
# only accepts the ServiceAccount token in kube-token
kube_port=18443
grafana_port=13001
cat >"${work}/kube_stub.py" <<'EOF'
import base64, json, pathlib, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

state = pathlib.Path(sys.argv[2])
prefix = "/api/v1/namespaces/grafana/secrets"

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body):
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def handle_any(self):
        if self.headers.get("Authorization") != "Bearer test-sa-token":
            return self.reply(401, {"kind": "Status", "code": 401})
        if not self.path.startswith(prefix):
            return self.reply(404, {"kind": "Status", "code": 404})
        name = self.path[len(prefix):].strip("/")
        secrets = json.loads(state.read_text())
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length)) if length else None
        if self.command == "GET" and name in secrets:
            return self.reply(200, secrets[name])
        if self.command == "POST" and not name:
            name = body["metadata"]["name"]
            if name in secrets:
                return self.reply(409, {"kind": "Status", "code": 409})
            secrets[name] = body
        elif self.command == "PATCH" and name in secrets:
            if self.headers.get("Content-Type") != "application/merge-patch+json":
                return self.reply(415, {"kind": "Status", "code": 415})
            secrets[name].setdefault("data", {}).update(body.get("data") or {})
        else:
            return self.reply(404, {"kind": "Status", "code": 404})
        state.write_text(json.dumps(secrets))
        return self.reply(201 if self.command == "POST" else 200, secrets[name])

    do_GET = do_POST = do_PATCH = handle_any

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
EOF
echo '{}' >"${work}/secrets.json"
echo -n test-sa-token >"${work}/kube-token"
python3 -I "${work}/kube_stub.py" "${kube_port}" "${work}/secrets.json" &
pids+=("$!")

api="http://127.0.0.1:${grafana_port}"
accounts='[{"name": "claude-agent", "role": "Viewer", "secretName": "claude-grafana-viewer-token", "secretKey": "GRAFANA_SERVICE_ACCOUNT_TOKEN", "secondsToLive": 0}]'
run=0
# run_script <exit code it must exit with> <environment, e.g. WAIT_SECONDS=5>..., its output in ${work}/run-<n>.log
function run_script() {
    local expected="$1" code=0
    shift
    run=$((run + 1))
    env -i PATH="${PATH}" GRAFANA_URL="${api}" GRAFANA_ADMIN_USER=admin GRAFANA_ADMIN_PASSWORD=ci-only \
        ACCOUNTS="${accounts}" NAMESPACE=grafana KUBERNETES_API="http://127.0.0.1:${kube_port}" \
        KUBERNETES_TOKEN_FILE="${work}/kube-token" KUBERNETES_CA_FILE= WAIT_SECONDS=10 "$@" \
        python3 -I "${SCRIPT}" >"${work}/run-${run}.log" 2>&1 || code=$?
    if [[ "${code}" != "${expected}" ]]; then
        fail "run ${run}: exited ${code}, not ${expected}"
        cat "${work}/run-${run}.log" >&2
    fi
}
function stored_token() {
    jq -r '.["claude-grafana-viewer-token"].data.GRAFANA_SERVICE_ACCOUNT_TOKEN // "" | @base64d' "${work}/secrets.json"
}
function set_stored_token() {
    jq --arg t "$(printf '%s' "$1" | base64 -w0)" '.["claude-grafana-viewer-token"].data.GRAFANA_SERVICE_ACCOUNT_TOKEN = $t' \
        "${work}/secrets.json" >"${work}/secrets.new" && mv "${work}/secrets.new" "${work}/secrets.json"
}
function grafana_get() {
    curl -sSf -u admin:ci-only "${api}$1"
}
function account() {
    grafana_get "/api/serviceaccounts/search?query=claude-agent" | jq -c '.serviceAccounts[] | select(.name == "claude-agent")'
}
function token_names() {
    grafana_get "/api/serviceaccounts/$(account | jq .id)/tokens" | jq -c '[.[].name]'
}
function token_works() {
    [[ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $1" "${api}/api/search?limit=1")" == 200 ]]
}
function token_fails() {
    ! token_works "$1"
}
# expect <description> <command that succeeds>...
function expect() {
    local description="$1"
    shift
    if "$@"; then echo "ok: ${description}"; else fail "${description}"; fi
}
function log_has() {
    grep -qF "$1" "${work}/run-${run}.log"
}

# Grafana isn't running: the CronJob's run fails, the hook's exits 0, so the release doesn't fail
run_script 1 WAIT_SECONDS=2
expect "not ready: it waits, then gives up" log_has "Grafana isn't ready after 2.0s"
run_script 0 WAIT_SECONDS=2 BEST_EFFORT=true
expect "not ready, as the hook: it leaves the tokens to the next run" log_has "Leaving the tokens to the next run"
run_script 0 WAIT_SECONDS=1 BEST_EFFORT=true GRAFANA_ADMIN_PASSWORD=
expect "no admin password: it is not ready" log_has "the admin Secret has no user or password"

# Started before Grafana, it waits for it, then creates the service account and its token
env -i PATH="${PATH}" GRAFANA_URL="${api}" GRAFANA_ADMIN_USER=admin GRAFANA_ADMIN_PASSWORD=ci-only \
    ACCOUNTS="${accounts}" NAMESPACE=grafana KUBERNETES_API="http://127.0.0.1:${kube_port}" \
    KUBERNETES_TOKEN_FILE="${work}/kube-token" KUBERNETES_CA_FILE= WAIT_SECONDS=180 \
    python3 -I "${SCRIPT}" >"${work}/run-first.log" 2>&1 &
first="$!"
sleep 2
GF_PATHS_HOME="${work}/grafana" GF_PATHS_DATA="${work}/grafana-data" GF_PATHS_LOGS="${work}/grafana-data/log" \
    GF_PATHS_PLUGINS="${work}/grafana-data/plugins" GF_SERVER_HTTP_ADDR=127.0.0.1 GF_SERVER_HTTP_PORT="${grafana_port}" \
    GF_SECURITY_ADMIN_PASSWORD=ci-only GF_ANALYTICS_REPORTING_ENABLED=false GF_ANALYTICS_CHECK_FOR_UPDATES=false \
    GF_PLUGINS_PREINSTALL_DISABLED=true GF_LOG_MODE=console \
    "${work}/grafana/bin/grafana" server --homepath "${work}/grafana" >"${work}/grafana.log" 2>&1 &
pids+=("$!")
if wait "${first}"; then
    echo "ok: started before Grafana, it waited and succeeded"
else
    fail "started before Grafana, it failed"
    cat "${work}/run-first.log" >&2
    tail -50 "${work}/grafana.log" >&2
fi
grep -qF "Waiting for Grafana" "${work}/run-first.log" || fail "it didn't wait for Grafana"
first_token="$(stored_token)"
expect "the Secret holds a token" test -n "${first_token}"
expect "the token works" token_works "${first_token}"
expect "the service account is a Viewer" test "$(account | jq -r .role)" == Viewer
expect "it has one token" test "$(token_names | jq length)" == 1
expect "the Secret is labelled" test "$(jq -r '.["claude-grafana-viewer-token"].metadata.labels["app.kubernetes.io/managed-by"]' "${work}/secrets.json")" == grafana-service-account-tokens

# Again: the token works, so nothing changes
names="$(token_names)"
run_script 0
expect "a working token is left alone" log_has "the token in Secret claude-grafana-viewer-token works, leaving it"
expect "the Secret's token is the same" test "$(stored_token)" == "${first_token}"
expect "no new token" test "$(token_names)" == "${names}"

# An invalid token: a new one, and the old ones deleted
curl -sSf -u admin:ci-only -H 'Content-Type: application/json' -d '{"name": "stray"}' \
    "${api}/api/serviceaccounts/$(account | jq .id)/tokens" >/dev/null
set_stored_token "glsa_not_a_real_token_00000000_00000000"
run_script 0
second_token="$(stored_token)"
expect "an invalid token is replaced" log_has "has a token that doesn't work, wrote new token"
expect "the new token works" token_works "${second_token}"
expect "the old tokens are deleted" test "$(token_names | jq length)" == 1
expect "the replaced token no longer works" token_fails "${first_token}"

# A token revoked in Grafana: a new one
account_id="$(account | jq .id)"
token_id="$(grafana_get "/api/serviceaccounts/${account_id}/tokens" | jq '.[0].id')"
curl -sSf -u admin:ci-only -X DELETE "${api}/api/serviceaccounts/${account_id}/tokens/${token_id}" >/dev/null
run_script 0
expect "a revoked token is replaced" token_works "$(stored_token)"
expect "it has one token" test "$(token_names | jq length)" == 1

# Another service account's token: replaced with one of this account's
other_id="$(curl -sSf -u admin:ci-only -H 'Content-Type: application/json' -d '{"name": "other", "role": "Viewer"}' "${api}/api/serviceaccounts" | jq .id)"
other_token="$(curl -sSf -u admin:ci-only -H 'Content-Type: application/json' -d '{"name": "other-token"}' "${api}/api/serviceaccounts/${other_id}/tokens" | jq -r .key)"
set_stored_token "${other_token}"
run_script 0
expect "another account's token is replaced" test "$(stored_token)" != "${other_token}"
expect "the other account's token is left in Grafana" token_works "${other_token}"

# The role changes: the service account's role is changed, its token kept
kept="$(stored_token)"
accounts="${accounts/\"Viewer\"/\"Editor\"}"
run_script 0
expect "the role is changed" test "$(account | jq -r .role)" == Editor
expect "the token is kept" test "$(stored_token)" == "${kept}"

# A missing Secret: created
echo '{}' >"${work}/secrets.json"
run_script 0
expect "a missing Secret is created" log_has "Secret claude-grafana-viewer-token doesn't exist, wrote new token"
expect "its token works" token_works "$(stored_token)"

# The Kubernetes API refuses: the account fails, and the hook still exits 0
echo -n wrong >"${work}/kube-token"
run_script 1
expect "a Kubernetes API error fails the run" log_has "claude-agent: failed: GET"
run_script 0 BEST_EFFORT=true
expect "as the hook, it leaves it to the next run" log_has "1 account(s) failed, leaving them to the next run"

if grep -l 'glsa_' "${work}"/run-*.log >&2; then
    fail "the script printed a token"
else
    echo "ok: no token in the script's output"
fi

if ((failures > 0)); then
    echo "${failures} serviceAccountTokens check(s) failed" >&2
    exit 1
fi
echo "serviceAccountTokens checks passed"
