// Renders ../../templates/github-payload.hbs as New Relic's workflows do, with Handlebars and New Relic's json, escape
// and eq helpers, for sample issues, and checks the body is the repository_dispatch event pc-dae-gitops/mac-k8s's
// alert_issues.py reads: an event_type and a client_payload with alerts, each with a valid fingerprint, a status,
// labels and annotations. The channel fills in eventType and receiver as notifications.tf does.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import Handlebars from "handlebars";

const hb = Handlebars.create();
// New Relic's helpers, see https://docs.newrelic.com/docs/alerts/get-notified/message-templates/
hb.registerHelper("json", (v) => new hb.SafeString(JSON.stringify(v === undefined ? null : v)));
hb.registerHelper("escape", (v) => new hb.SafeString(JSON.stringify(String(v ?? "")).slice(1, -1)));
hb.registerHelper("eq", function (a, b, options) {
  return a === b ? options.fn(this) : options.inverse(this);
});

const source = readFileSync(new URL("../../templates/github-payload.hbs", import.meta.url), "utf8")
  .replace("{{json eventType}}", JSON.stringify("grafana-alert"))
  .replace("{{json receiver}}", JSON.stringify("github-aws-eks-voters"));
const render = hb.compile(source, { noEscape: true });

// alert_issues.py's FINGERPRINT_RE
const FINGERPRINT = /^[A-Za-z0-9_.:-]{1,128}$/;

const issue = {
  issueId: "4c2f8e7a-1b3d-4e5f-9a8b-7c6d5e4f3a2b",
  issueTitle: 'Pod is crash looping, "voters-api"',
  issuePageUrl: "https://radar-api.service.eu.newrelic.com/accounts/1/issues/4c2f8e7a",
  priority: "HIGH",
  createdAt: 1766530800000,
  accumulations: {
    conditionName: ["KubePodCrashLooping"],
    policyName: ["Kubernetes"],
    conditionDescription: ["Pod is crash looping. A container has been in CrashLoopBackOff for 15 minutes."],
    runbookUrl: ["https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubepodcrashlooping"],
    rawTag: {
      "k8s.cluster.name": ["voters"],
      "k8s.namespace.name": ["voters"],
      "k8s.pod.name": ["voters-api-0"],
      "k8s.container.name": ["api"],
    },
  },
};

function alertOf(body) {
  const event = JSON.parse(body);
  assert.equal(event.event_type, "grafana-alert");
  const payload = event.client_payload;
  assert.equal(payload.source, "newrelic");
  assert.equal(payload.receiver, "github-aws-eks-voters");
  // GitHub allows at most 10 client_payload keys
  assert.ok(Object.keys(payload).length <= 10);
  assert.equal(payload.alerts.length, 1);
  const alert = payload.alerts[0];
  assert.match(alert.fingerprint, FINGERPRINT);
  return { payload, alert };
}

test("a firing issue is a firing alert with the facets as labels", () => {
  const { payload, alert } = alertOf(render(issue));
  assert.equal(payload.status, "firing");
  assert.equal(alert.status, "firing");
  assert.equal(alert.fingerprint, issue.issueId);
  assert.equal(alert.labels.alertname, "KubePodCrashLooping");
  assert.equal(alert.labels.cluster, "voters");
  assert.equal(alert.labels.namespace, "voters");
  assert.equal(alert.labels.pod, "voters-api-0");
  assert.equal(alert.labels.severity, "warning");
  assert.equal(alert.labels["k8s.pod.name"], "voters-api-0");
  assert.equal(alert.annotations.summary, issue.issueTitle);
  assert.equal(alert.annotations.runbook_url, issue.accumulations.runbookUrl[0]);
  assert.equal(alert.endsAt, "");
});

test("a closed issue is a resolved alert with the same fingerprint", () => {
  const { payload, alert } = alertOf(render({ ...issue, priority: "CRITICAL", issueClosedAt: 1766534400000 }));
  assert.equal(payload.status, "resolved");
  assert.equal(alert.status, "resolved");
  assert.equal(alert.fingerprint, issue.issueId);
  assert.equal(alert.labels.severity, "critical");
  assert.equal(alert.endsAt, 1766534400000);
});

test("an issue without tags, description or runbook, e.g. KubernetesMetricsAbsent's, is still valid JSON", () => {
  const { alert } = alertOf(
    render({
      ...issue,
      accumulations: { conditionName: ["KubernetesMetricsAbsent"], policyName: ["Kubernetes platform"] },
    }),
  );
  assert.equal(alert.labels.cluster, "");
  assert.equal(alert.annotations.description, "");
  assert.equal(alert.annotations.runbook_url, "");
});

test("tag values with quotes and backslashes are escaped", () => {
  const { alert } = alertOf(
    render({ ...issue, accumulations: { ...issue.accumulations, rawTag: { "k8s.cluster.name": ['a"b\\c'] } } }),
  );
  assert.equal(alert.labels.cluster, 'a"b\\c');
  assert.equal(alert.labels["k8s.cluster.name"], 'a"b\\c');
});

// nr-agent's conditions facet by nri-kubernetes' attributes, its logs' by newrelic-logging's, the Flux and
// ExternalSecret conditions by kube-state-metrics' labels and the APM conditions by the Java agent's tags.namespace
const sourceTags = {
  "nr-agent": { clusterName: ["voters"], namespaceName: ["voters"], podName: ["voters-api-0"], containerName: ["api"] },
  logs: { cluster_name: ["voters"], namespace_name: ["voters"], pod_name: ["voters-api-0"], container_name: ["api"] },
  flux: {
    clusterName: ["voters"],
    customresource_kind: ["HelmRelease"],
    exported_namespace: ["voters"],
    name: ["voters-api"],
  },
};

for (const [source, rawTag] of Object.entries(sourceTags)) {
  test(`the ${source} facets are the cluster, namespace and pod labels`, () => {
    const { alert } = alertOf(render({ ...issue, accumulations: { ...issue.accumulations, rawTag } }));
    assert.equal(alert.labels.cluster, "voters");
    assert.equal(alert.labels.namespace, "voters");
    assert.equal(alert.labels.pod, source === "flux" ? "" : "voters-api-0");
    for (const [key, [value]] of Object.entries(rawTag)) {
      assert.equal(alert.labels[key], value);
    }
  });
}

test("an APM issue has its app's namespace and no cluster", () => {
  const { alert } = alertOf(
    render({
      ...issue,
      accumulations: {
        ...issue.accumulations,
        conditionName: ["ApmErrorRateHigh"],
        rawTag: { appName: ["voters-api"], "tags.namespace": ["voters"] },
      },
    }),
  );
  assert.equal(alert.labels.alertname, "ApmErrorRateHigh");
  assert.equal(alert.labels.cluster, "");
  assert.equal(alert.labels.namespace, "voters");
  assert.equal(alert.labels.appName, "voters-api");
});
