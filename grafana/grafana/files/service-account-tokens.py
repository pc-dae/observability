#!/usr/bin/env python3
"""Creates Grafana service accounts and their tokens, and keeps each token in a Kubernetes Secret.

Run by the grafana chart's serviceAccountTokens Job and CronJob, see templates/service-account-tokens.yaml and
README.md. Python's standard library only, so it runs on the python image as it is. For each account in ACCOUNTS it:
- finds the Grafana service account by name, or creates it, and sets its role if it has changed
- leaves the Secret alone when the token it holds still works for that service account
- otherwise creates a token, writes it to the Secret, and deletes the account's other tokens
It never prints a token. It is idempotent, running it again changes nothing while the tokens work.

With DELETE_PUSHSECRETS set it does none of that, and instead deletes the chart's PushSecrets, the Helm pre-delete hook,
as Helm doesn't delete hook objects on uninstall. It's best effort: it exits 0 whatever happens, as a failed pre-delete
hook leaves the release unable to uninstall, which is worse than a leftover PushSecret.

Environment:
  GRAFANA_URL          Grafana's URL, e.g. http://grafana.grafana.svc
  GRAFANA_ADMIN_USER, GRAFANA_ADMIN_PASSWORD
                       the admin login, from the admin Secret. When either is missing Grafana is treated as not ready
  ACCOUNTS             JSON list of {name, role, secretName, secretKey, secondsToLive}
  WAIT_SECONDS         how long to wait for Grafana to be ready, default 300
  BEST_EFFORT          "true" to exit 0 when Grafana isn't ready in time, or an account fails, e.g. the Helm hook,
                       which mustn't fail the release while Grafana is starting, the CronJob catches up
  NAMESPACE            the namespace of the Secrets
  KUBERNETES_API       the Kubernetes API's URL, default https://kubernetes.default.svc
  KUBERNETES_TOKEN_FILE, KUBERNETES_CA_FILE
                       the ServiceAccount's token and CA, default the pod's. KUBERNETES_CA_FILE "" for an http API
  DELETE_PUSHSECRETS   JSON list of the names of the PushSecrets, external-secrets.io/v1alpha1, in NAMESPACE to delete,
                       instead of making the tokens. GRAFANA_URL and ACCOUNTS aren't needed then
"""

import base64
import datetime
import json
import os
import secrets
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
ROLES = ("Viewer", "Editor", "Admin", "None")


class HTTPError(Exception):
    def __init__(self, method, url, status, body):
        # The body never holds a token: Grafana returns a token only in a 200 response to creating one
        super().__init__(f"{method} {url}: HTTP {status}: {body[:300]}")
        self.status = status


def log(message):
    print(f"{datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='seconds')} {message}", flush=True)


def request(method, url, headers=None, body=None, context=None, timeout=10):
    """Returns the status and the JSON response, or None when it is empty. Raises HTTPError on a 4xx or 5xx."""
    data = None
    headers = dict(headers or {})
    if body is not None:
        data = json.dumps(body).encode()
        headers.setdefault("Content-Type", "application/json")
    headers.setdefault("Accept", "application/json")
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=context) as response:
            raw = response.read()
            return response.status, (json.loads(raw) if raw.strip() else None)
    except urllib.error.HTTPError as e:
        raise HTTPError(method, url.split("?")[0], e.code, e.read().decode(errors="replace")) from None


class Grafana:
    def __init__(self, url, user, password):
        self.url = url.rstrip("/")
        credentials = base64.b64encode(f"{user}:{password}".encode()).decode()
        self.headers = {"Authorization": f"Basic {credentials}"}

    def call(self, method, path, body=None):
        return request(method, self.url + path, self.headers, body)[1]

    def healthy(self):
        try:
            _, health = request("GET", self.url + "/api/health", timeout=5)
            return (health or {}).get("database") == "ok"
        except (HTTPError, OSError, ValueError):
            return False

    def token_works(self, token, account):
        """True when the token is valid and is a token of the service account account."""
        headers = {"Authorization": f"Bearer {token}"}
        try:
            # A service account's token signs in as the service account. /api/user returns its login, and its uid,
            # service-account:<id>, its id is 0
            _, user = request("GET", self.url + "/api/user", headers)
        except HTTPError as e:
            if e.status in (401, 403, 404):
                return False
            raise
        user = user or {}
        return user.get("uid") == f"service-account:{account['id']}" or (
            bool(account.get("login")) and user.get("login") == account["login"])

    def find_account(self, name):
        query = urllib.parse.urlencode({"query": name, "perpage": 1000})
        result = self.call("GET", f"/api/serviceaccounts/search?{query}") or {}
        for account in result.get("serviceAccounts") or []:
            if account.get("name") == name:
                return account
        return None


class Kubernetes:
    def __init__(self, api, namespace, token_file, ca_file):
        self.api = api.rstrip("/")
        self.namespace = urllib.parse.quote(namespace)
        self.base = f"{self.api}/api/v1/namespaces/{self.namespace}/secrets"
        self.token_file = token_file
        self.context = ssl.create_default_context(cafile=ca_file) if ca_file else None

    def call_url(self, method, url, body=None, content_type=None):
        with open(self.token_file) as f:  # the projected token is refreshed, so it is read each time
            headers = {"Authorization": f"Bearer {f.read().strip()}"}
        if content_type:
            headers["Content-Type"] = content_type
        return request(method, url, headers, body, self.context)[1]

    def call(self, method, path, body=None, content_type=None):
        return self.call_url(method, self.base + path, body, content_type)

    def delete_pushsecret(self, name):
        """Deletes the PushSecret name, returns False when it was already gone."""
        url = (f"{self.api}/apis/external-secrets.io/v1alpha1/namespaces/{self.namespace}/pushsecrets/"
               f"{urllib.parse.quote(name)}")
        try:
            self.call_url("DELETE", url)
        except HTTPError as e:
            if e.status == 404:
                return False
            raise
        return True

    def secret_value(self, name, key):
        try:
            secret = self.call("GET", f"/{urllib.parse.quote(name)}")
        except HTTPError as e:
            if e.status == 404:
                return None, False
            raise
        value = ((secret or {}).get("data") or {}).get(key)
        return (base64.b64decode(value).decode() if value else None), True

    def write_secret(self, name, key, value, exists):
        data = {key: base64.b64encode(value.encode()).decode()}
        if exists:
            self.call("PATCH", f"/{urllib.parse.quote(name)}", {"data": data}, "application/merge-patch+json")
        else:
            self.call("POST", "", {
                "apiVersion": "v1",
                "kind": "Secret",
                "type": "Opaque",
                "metadata": {
                    "name": name,
                    "labels": {"app.kubernetes.io/managed-by": "grafana-service-account-tokens"},
                },
                "data": data,
            })


def wait_for_grafana(url, user, password, wait_seconds):
    deadline = time.monotonic() + wait_seconds
    while True:
        if user and password:
            grafana = Grafana(url, user, password)
            if grafana.healthy():
                return grafana
            reason = f"{url}/api/health isn't ok"
        else:
            reason = "the admin Secret has no user or password"
        if time.monotonic() >= deadline:
            log(f"Grafana isn't ready after {wait_seconds}s: {reason}")
            return None
        log(f"Waiting for Grafana: {reason}")
        time.sleep(min(5, max(0.1, deadline - time.monotonic())))


def reconcile(grafana, kubernetes, account):
    name, role = account["name"], account.get("role") or "Viewer"
    secret_name, secret_key = account["secretName"], account["secretKey"]
    existing = grafana.find_account(name)
    if existing is None:
        existing = grafana.call("POST", "/api/serviceaccounts", {"name": name, "role": role, "isDisabled": False})
        log(f"{name}: created service account {existing['id']} with role {role}")
    elif existing.get("role") != role:
        grafana.call("PATCH", f"/api/serviceaccounts/{existing['id']}", {"role": role})
        log(f"{name}: changed service account {existing['id']}'s role from {existing.get('role')} to {role}")
    account_id = existing["id"]
    if existing.get("isDisabled"):
        grafana.call("PATCH", f"/api/serviceaccounts/{account_id}", {"isDisabled": False})
        log(f"{name}: enabled service account {account_id}")

    token, secret_exists = kubernetes.secret_value(secret_name, secret_key)
    if token and grafana.token_works(token, existing):
        log(f"{name}: the token in Secret {secret_name} works, leaving it")
        return
    why = "has no token" if not token else "has a token that doesn't work"
    why = why if secret_exists else "doesn't exist"
    # Unique, Grafana refuses a second token of the same name
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d%H%M%S")
    body = {"name": f"{name}-{stamp}-{secrets.token_hex(3)}"}
    if int(account.get("secondsToLive") or 0) > 0:
        body["secondsToLive"] = int(account["secondsToLive"])
    created = grafana.call("POST", f"/api/serviceaccounts/{account_id}/tokens", body)
    kubernetes.write_secret(secret_name, secret_key, created["key"], secret_exists)
    log(f"{name}: Secret {secret_name} {why}, wrote new token {created['name']} to its {secret_key} key")
    for old in grafana.call("GET", f"/api/serviceaccounts/{account_id}/tokens") or []:
        if old.get("id") != created["id"]:
            grafana.call("DELETE", f"/api/serviceaccounts/{account_id}/tokens/{old['id']}")
            log(f"{name}: deleted old token {old.get('name')}")


def kubernetes_client():
    return Kubernetes(os.environ.get("KUBERNETES_API", "https://kubernetes.default.svc"), os.environ["NAMESPACE"],
                      os.environ.get("KUBERNETES_TOKEN_FILE", f"{SA_DIR}/token"),
                      os.environ.get("KUBERNETES_CA_FILE", f"{SA_DIR}/ca.crt"))


def delete_pushsecrets(names_json):
    """The pre-delete hook: deletes each PushSecret, and exits 0 whatever happens, so it never blocks the uninstall."""
    try:
        names = json.loads(names_json)
        if not isinstance(names, list) or not all(isinstance(n, str) and n for n in names):
            raise ValueError("not a list of names")
        kubernetes = kubernetes_client()
    except (KeyError, OSError, ValueError) as e:
        log(f"Can't delete the PushSecrets, leaving them: {e!r}")
        return 0
    for name in names:
        try:
            if kubernetes.delete_pushsecret(name):
                log(f"PushSecret {name}: deleted")
            else:
                log(f"PushSecret {name}: already gone")
        except (HTTPError, OSError, ValueError) as e:
            log(f"PushSecret {name}: couldn't delete it, leaving it: {e}")
    return 0


def main():
    if os.environ.get("DELETE_PUSHSECRETS"):
        return delete_pushsecrets(os.environ["DELETE_PUSHSECRETS"])
    accounts = json.loads(os.environ.get("ACCOUNTS") or "[]")
    for account in accounts:
        missing = [k for k in ("name", "secretName", "secretKey") if not account.get(k)]
        if missing or (account.get("role") or "Viewer") not in ROLES:
            log(f"Invalid account {account.get('name')}: needs name, secretName, secretKey and a role in {ROLES}")
            return 2
    best_effort = os.environ.get("BEST_EFFORT") == "true"
    grafana = wait_for_grafana(os.environ["GRAFANA_URL"], os.environ.get("GRAFANA_ADMIN_USER"),
                               os.environ.get("GRAFANA_ADMIN_PASSWORD"), float(os.environ.get("WAIT_SECONDS", "300")))
    if grafana is None:
        if best_effort:
            log("Leaving the tokens to the next run")
            return 0
        return 1
    kubernetes = kubernetes_client()
    failed = 0
    for account in accounts:
        try:
            reconcile(grafana, kubernetes, account)
        except (HTTPError, OSError, KeyError, ValueError) as e:
            log(f"{account['name']}: failed: {e}")
            failed += 1
    if failed and best_effort:
        log(f"{failed} account(s) failed, leaving them to the next run")
        return 0
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
