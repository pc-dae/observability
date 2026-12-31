> **Classification:** Internal
> **Document Status:** Draft v0.1
> **Review Status:** Unreviewed AI output

# Grafana

The `grafana` Helm chart deploys Grafana on a Kind, OpenShift or AWS EKS cluster, with datasources for VictoriaMetrics, Mimir and Loki and a set of Kubernetes dashboards. It wraps the upstream [grafana](https://github.com/grafana-community/helm-charts/tree/main/charts/grafana) chart (13.2.7, Grafana 13.2.3). Upstream settings go under the `grafana:` key in `values.yaml`.

The Grafana chart now lives in the grafana-community repository; the copy in the `grafana` repository is no longer updated.

## Datasources

| Name | UID | URL, set by `datasources.<uid>.url` |
| --- | --- | --- |
| VictoriaMetrics | `victoriametrics` | `http://vmsingle-vm.victoria-metrics.svc:8428`, or `http://vmselect-vm.victoria-metrics.svc:8481/select/0/prometheus` for the victoria-metrics chart's `mode: cluster` |
| Mimir | `mimir` | `http://mimir-gateway.mimir.svc/prometheus`, only provisioned when `datasources.mimir.enabled` is true |
| Loki | `loki` | `http://loki.loki.svc:3100`, or `http://loki-gateway.loki.svc` for the loki chart's `mode: distributed` |
| Tempo | `tempo` | `http://tempo.tempo.svc:3200`, only provisioned when `datasources.tempo.enabled` is true, see [tempo](../tempo/README.md) |

The Tempo data source links each span to its pod's logs in the Loki data source, selecting on the span's `k8s.namespace.name` and `k8s.pod.name`, which the otel gateway adds. Its service map uses the metrics Tempo's metrics generator writes, when the tempo chart's `metricsGenerator` is enabled, from the data source `datasources.tempo.serviceMapDatasource`, or `datasources.default` when that is empty.

Each data source has `jsonData.manageAlerts: false`. Every alert rule is Grafana-managed, see [Alert rules](#alert-rules), and VictoriaMetrics, Mimir and Loki run no ruler Grafana can reach, so Grafana doesn't ask them for data-source-managed rules. Otherwise it would each time someone opens Alerting → Alert rules, and log a 502 error for each, which `KubePodLogErrors` counts for Grafana's own pod. Set it to `true` on a data source whose backend gets a ruler, e.g. vmalert, to see and edit its rules in Grafana.

`datasources.default` is the uid of the default data source, `victoriametrics` unless it is set, e.g. to `mimir`, which must then be enabled. Rendering fails if it isn't a provisioned data source.

The URLs assume the [victoria-metrics](../victoria-metrics/README.md), [mimir](../mimir/README.md) and [loki](../loki/README.md) charts are deployed in namespaces of the same names. If they aren't, or a chart's mode changes, set the URLs under `datasources`. `templates/release.yaml` sets them on the data sources of the same uid under `grafana.datasources`, unless a data source there already has a `url`.

The Prometheus dashboards have a data source variable with no current value, so they open with Grafana's default data source, `datasources.default`, e.g. Mimir, and can be switched to VictoriaMetrics or Mimir. The New Relic Comparison dashboards' queries are PromQL, so they work with both: `build_pages.py` converts the metrics tests' MetricsQL, see [newrelic-comparison](newrelic-comparison/README.md).

## Dashboards

The dashboards are stored in this repository under `grafana/dashboards/<folder>/`, so their versions are fixed and don't depend on internet access at runtime. The chart creates one ConfigMap per JSON file. Grafana's dashboard sidecar then loads each dashboard into the Grafana folder set in `dashboards.folders`.

To stop a file from loading, list its name, without `.json`, under the folder's `exclude`. The "Loaded by default" column shows which dashboards are excluded to start with.

| Folder | Dashboard | Loaded by default | Source | Licence |
| --- | --- | --- | --- | --- |
| Kubernetes | Kubernetes / Views / Global, Namespaces, Nodes, Pods | Yes | [dotdc/grafana-dashboards-kubernetes](https://github.com/dotdc/grafana-dashboards-kubernetes) | Apache 2.0 |
| Kubernetes | Kubernetes / System / API Server, CoreDNS | Yes | [dotdc/grafana-dashboards-kubernetes](https://github.com/dotdc/grafana-dashboards-kubernetes) | Apache 2.0 |
| Kubernetes | Node Exporter Full | Yes | [rfmoz/grafana-dashboards](https://github.com/rfmoz/grafana-dashboards) | LGPL 3.0 |
| Kubernetes | Kubernetes / Logs, Kubernetes / Events (Loki) | Yes | This repository | |
| Kubernetes | Hosts / Logs (Loki), the logs of the VMs with the [host collectors](../otel/host/README.md), by host group and host | Yes | This repository | |
| VictoriaMetrics | VictoriaMetrics - single-node, operator | Yes | [VictoriaMetrics/VictoriaMetrics](https://github.com/VictoriaMetrics/VictoriaMetrics/tree/master/dashboards) | Apache 2.0 |
| VictoriaMetrics | VictoriaMetrics - vmagent | No, it needs vmagent, which is disabled in the victoria-metrics chart | [VictoriaMetrics/VictoriaMetrics](https://github.com/VictoriaMetrics/VictoriaMetrics/tree/master/dashboards) | Apache 2.0 |
| Loki | Loki - ingestion and performance | Yes | This repository | |
| New Relic Comparison | New Relic / Kubernetes Cluster Overview, Host Summary, Kubernetes Workloads, and a dashboard for each New Relic UI page the metrics tests cover, the pod, container, host and Kubernetes node pages, with the same charts as New Relic's, see [newrelic-comparison](newrelic-comparison/README.md) | Yes | This repository | |

The OpenTelemetry folder holds the [OpenTelemetry Collector](https://grafana.com/grafana/dashboards/15983) dashboard, revision 31, for the collectors' own metrics. Grafana downloads it from grafana.com when it starts, so it needs internet access. It's GPL-3.0 licensed, so it isn't stored in this repository. It's configured under `grafana.dashboardProviders` and `grafana.dashboards`; if you set `grafana.dashboardProviders` in the HelmRelease values, include the `opentelemetry` provider to keep it.

The Loki folder holds the Loki - ingestion and performance dashboard, which has these rows:

- **Overview:** version, uptime, lines and bytes received, active streams and discarded lines
- **Ingestion:** lines and bytes received by tenant and format, discarded lines by reason, push request rate, latency and average line size
- **Ingester and storage:** streams, chunks, chunk flush failures, bytes stored, compression ratio and write ahead log usage
- **Queries:** query request rate and p99 latency by route, queries in progress and queued, 5xx errors, result lines and result cache hit ratio
- **Resources:** CPU, memory, goroutines and restarts

Select the cluster, job and instance at the top. VictoriaMetrics' ingestion and performance are shown by the VictoriaMetrics - single-node dashboard, e.g. its rows for ingestion rate, active series, query latency and resource usage.

### Where the data comes from

The Prometheus dashboards need metrics that the otel collectors send when `targets.victoriametrics` is enabled; see the [otel README](../otel/README.md):

| Dashboards | Metrics | Collected by |
| --- | --- | --- |
| Kubernetes views | kube-state-metrics, cAdvisor, kubelet `/metrics` | otel-cluster, otel-node |
| Global and Nodes views, Node Exporter Full | node-exporter | otel-node. node-exporter must be deployed; pc-dae-gitops doesn't deploy it yet |
| API Server, CoreDNS | API server, CoreDNS | otel-cluster |
| OpenTelemetry Collector | the collectors' own metrics | all collectors |
| VictoriaMetrics - single-node, operator | VictoriaMetrics and operator metrics | otel-cluster |
| Loki - ingestion and performance | Loki metrics | otel-cluster |

Every series has a `cluster` label, which the gateway sets from `clusterName`. The Loki dashboards use the `k8s_*` labels Loki creates from OTLP resource attributes. Kubernetes events have `service_name="kubernetes-events"`, and their reason, type and object are structured metadata.

The files were downloaded on 30 September 2026 from these commits:

| File | Commit |
| --- | --- |
| `k8s-views-global.json` | dotdc `42a9975` |
| `k8s-views-namespaces.json` | dotdc `a5ce3d4` |
| `k8s-views-nodes.json` | dotdc `b4e0422` |
| `k8s-views-pods.json` | dotdc `e4faf59` |
| `k8s-system-api-server.json` | dotdc `055be49` |
| `k8s-system-coredns.json` | dotdc `a240082` |
| `node-exporter-full.json` | rfmoz `99a25cc` |
| `victoriametrics.json` | VictoriaMetrics `c2dd929` |
| `vmagent.json`, `operator.json` | VictoriaMetrics `0b9d4fe` |

`k8s-logs.json`, `k8s-events.json` and `loki/loki.json` were written for this repository.

Kubernetes / Logs and Hosts / Logs select lines on their level with the **Level** variable, which filters on Loki's `detected_level`: the line's OTLP severity, or, when it has none, the level in its text, e.g. `level=error` or `"level":"error"`, or `unknown` when it has neither. Choose one or more of `critical`, `fatal`, `error`, `warn`, `info`, `debug`, `trace` and `unknown`, e.g. `error` and `critical` for a pod's problems. In Explore, or a query of your own, add `| detected_level=~"error|critical"` after the stream selector, e.g. `{k8s_cluster_name="voters", k8s_namespace_name="otel"} | detected_level="error"`. [`bin/ci-grafana-rules.sh`](../bin/ci-grafana-rules.sh) checks the Kubernetes / Logs panels' queries on Loki with sample logs.

The dashboards choose their datasource with a template variable, so they work with any Prometheus-compatible datasource without editing.

Grafana's built-in Logs Drilldown app (Drilldown → Logs) lets you browse the Loki logs without a dashboard.

### Adding dashboards

There are three ways to add dashboards:

1. **In this repository.** Add a JSON file to an existing folder under `grafana/dashboards/`. For a new Grafana folder, add a directory and an entry to `dashboards.folders`:

   ```yaml
   dashboards:
     folders:
       my-team:
         enabled: true
         title: My Team
   ```

   Export the dashboard JSON from Grafana (Share → Export) without "Export for sharing externally". Use a datasource template variable, or the `victoriametrics` / `loki` UIDs. Keep each file under 1MiB, the ConfigMap size limit.

2. **From another app.** A ConfigMap in any namespace with the label `grafana_dashboard: "1"` is loaded as well. Its `grafana_folder` annotation sets the folder, which lets an app ship its own dashboard:

   ```yaml
   apiVersion: v1
   kind: ConfigMap
   metadata:
     name: my-app-dashboard
     labels:
       grafana_dashboard: "1"
     annotations:
       grafana_folder: My App
   data:
     my-app.json: |
       { ...dashboard JSON... }
   ```

3. **From grafana.com or a URL.** Grafana downloads these when it starts, so they need internet access. Add a dashboard provider and the dashboards together in the HelmRelease values; the provider logs errors if it has no dashboards:

   ```yaml
   grafana:
     dashboardProviders:
       dashboardproviders.yaml:
         apiVersion: 1
         providers:
           - name: extra
             folder: Extra
             type: file
             options:
               path: /var/lib/grafana/dashboards/extra
     dashboards:
       extra:
         cert-manager:
           gnetId: 20842
           revision: 3
           datasource: VictoriaMetrics
   ```

   Use `url:` in place of `gnetId:` to download a dashboard from any URL. Setting `dashboardProviders` replaces the default list, so include the `opentelemetry` provider if you want to keep the OpenTelemetry Collector dashboard.

## Admin login

When `grafana.admin.existingSecret` is empty, the chart creates the `grafana` secret with the user `admin` and a random password:

```bash
kubectl -n grafana get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d
```

To set the password yourself, create a Secret with the keys `admin-user` and `admin-password`, e.g. using an ExternalSecret from Vault, and set `grafana.admin.existingSecret` to its name. pc-dae-gitops does this with the `grafana-admin` secret. Persistence is off, so Grafana sets the admin password from the Secret each time it starts.

Persistence is off, because the dashboards and datasources are provisioned from the chart. Enable `grafana.persistence` to keep dashboards created in the UI.

## Alerts to GitHub

`alerting.github` sends Grafana's alerts to the configuration repository of the cluster each alert is about, as a GitHub [`repository_dispatch`](https://docs.github.com/en/rest/repos/repos#create-a-repository-dispatch-event) event. That repository's alerts workflow calls pc-dae-gitops/mac-k8s's `alert-issues` workflow, which opens an issue labelled `alert` and `claude` for each alert, comments while it fires and closes it when it resolves. It's off by default, so a cluster that doesn't set it sees no change.

When it's on, the chart renders two of Grafana's alerting provisioning files:

- `contactpoints.yaml`: one webhook contact point per entry in `repositories`, named and with uid `github-<name>`. Each posts to `<apiUrl>/repos/<repository>/dispatches`, with at most `maxAlerts` alerts per notification.
- `policies.yaml`: the notification policy. Alerts whose `cluster` label is one of an entry's `clusters`, or matches its `clusterRegex`, go to that entry's contact point. Alerts that match no route go to `default`'s contact point, e.g. a rule's No data and Error alerts, which have no `cluster` label. This policy tree replaces the organisation's.

```yaml
alerting:
  github:
    enabled: true
    app:
      enabled: true
      appId: "1234567"
      installationId: "98765432"
      privateKeySecret:
        name: github-alerts-app # Secret in the release namespace with the App's private key, e.g. from Vault
        key: private-key
    repositories:
      - name: aws-eks-voters
        repository: pc-dae-gitops/aws-eks-voters
        clusters: [voters]
      - name: prod-env
        repository: pc-dae-gitops/prod-env
        clusterRegex: prod-.* # Grafana anchors it
    default: aws-eks-voters
```

A configuration repository's grafana app sets these from its cluster-config, e.g. `name: ${GitHubRepo}`, `repository: ${GitHubOrg}/${GitHubRepo}` and `clusters: [${clusterName}]`.

### The token

`repository_dispatch` needs a token with Contents write on the configuration repositories. There are two ways to give Grafana one.

**A GitHub App, `app.enabled: true`**, the way to use. A dedicated App, e.g. `pc-dae-claude-mon`, with only the Contents read and write repository permission, no webhook, installed only on the configuration repositories. Its installation tokens last an hour, so Grafana can't read one when it starts and keep it. Instead:

- `templates/github-app.yaml` renders an [External Secrets Operator](https://external-secrets.io/latest/api/generator/github/) `GithubAccessToken` generator, `<release>-github-alerts`. It mints an installation token from `appId`, `installationId` and the private key in `privateKeySecret`, limited to `contents: write` on the `repositories`' repositories. They must all have the same owner, the installation's.
- An `ExternalSecret`, `app.secretName`, gets a new token every `app.refreshInterval`, 30 minutes by default. Its template renders the contact points and the policy, with the token, as `github-contactpoints.yaml` and `github-policies.yaml` in a Secret labelled `grafana_alert: "1"`, or `grafana.sidecar.alerts`' `label` and `labelValue` when they're set.
- The chart turns on the upstream chart's alerts sidecar, `grafana.sidecar.alerts.enabled`. The sidecar writes the Secret's files to `/etc/grafana/provisioning/alerting` and calls Grafana's `/api/admin/provisioning/alerting/reload` whenever the Secret changes. So the contact points always have a token less than an hour old, without Grafana restarting.

Both IDs are numbers. GitHub shows the App ID on the App's settings page and the installation ID at the end of the installation's settings URL, `https://github.com/organizations/<owner>/settings/installations/<installation ID>`. The generator needs the installation ID, it can't look it up.

It needs External Secrets Operator v0.10 or later, and v0.12.1 runs on the clusters. The sidecar must watch Secrets, so `grafana.sidecar.alerts.resource` can't be `configmap`. If you set `grafana.sidecar.alerts.searchNamespace` or `resourceName`, include the release namespace and `secret/<app.secretName>`. Until the ExternalSecret has run once, Grafana has no GitHub contact points or policy, so alert rules provisioned in `grafana.alerting` mustn't name a `github-<name>` contact point.

**A static token, `app.enabled: false`.** A fine-grained token with Contents read and write on the configuration repositories only, in the Secret `tokenSecret` names, e.g. from Vault. The files are the upstream chart's `alerting` provisioning files, `contactpoints.yaml` and `policies.yaml`. The token is passed to Grafana as the `GITHUB_ALERTS_TOKEN` environment variable, and the contact points refer to it as `$GITHUB_ALERTS_TOKEN`, which Grafana expands when it reads them. So the token is never in values or ConfigMaps, but Grafana only reads it when it starts: restart Grafana after rotating it.

**The grouping and timings** are `groupBy`, `groupWait`, `groupInterval` and `repeatInterval`:

- `groupWait` is how long a new alert waits before it's sent, after the rule's pending period.
- `repeatInterval` is how often a firing alert gets a "still firing" comment.
- `groupInterval` is how soon a change in a group, such as a new or resolved alert, is sent.

`groupBy` must include `cluster`, so that each notification is for one repository.

Rendering fails in these cases:

- `repositories` is empty, or has two entries with the same name.
- A `repository` isn't `<owner>/<repo>`.
- `default` isn't one of the entries' names.
- `groupBy` lacks `cluster`.
- `grafana.alerting` already sets `contactpoints.yaml` or `policies.yaml`.
- Without the App, `tokenSecret.name` is empty.
- With the App, `appId` or `installationId` isn't a number, `privateKeySecret` is empty, the repositories have more than one owner, or `grafana.sidecar.alerts.resource` is `configmap`.

**The payload** is [`files/github-dispatch-payload.tmpl`](grafana/files/github-dispatch-payload.tmpl), a Grafana notification template that needs Grafana 12 or later. It renders `event_type: grafana-alert` and a `client_payload` with `source`, `group`, `receiver`, `status` and `alerts`. Each alert has `status`, `fingerprint`, `labels`, `annotations`, `startsAt`, `endsAt`, `generatorURL`, `dashboardURL`, `panelURL`, `silenceURL` and `valueString`. GitHub allows at most 10 `client_payload` keys. mac-k8s's `alert_issues.py` parses this shape, so keep it. Two layers expand the file before Grafana's notifier renders it, so the chart escapes it for both:

- A Go template: the upstream chart runs `tpl` on alerting files, with a static token, and External Secrets Operator renders the ExternalSecret's template, with the App. So `{{` becomes `{{"{{"}}`.
- Grafana expands `$VAR` in provisioning files, so `$` becomes `$$`.

[`payload-test`](payload-test/payload_test.go) checks the payload. [`bin/ci-grafana-alerting.sh`](../bin/ci-grafana-alerting.sh) renders this chart and then the upstream chart, with a static token and with the App. With the App, the test first renders the ExternalSecret's `github-contactpoints.yaml` template as External Secrets Operator does, with a test token. It then expands the contact points the way Grafana's provisioning does, and renders each contact point's payload with Grafana's own alerting library, `github.com/grafana/alerting`. It covers a firing alert, a grouped resolve and an alert with no cluster label, and compares the results with [`payload-test/testdata`](payload-test/testdata), the payloads mac-k8s's `alert-issues` tests parse. The script also validates the generator and the ExternalSecret with `kubeconform` against External Secrets Operator v0.12.1's CRDs, and checks the upstream chart's alerts sidecar and Grafana's volume mounts.

## Alert rules

`alerting.rules` provisions Grafana-managed alert rules on Kubernetes state, resource usage and pods' logs, so `alerting.github`, or any other notification policy, has alerts to send. It's off by default, so a cluster that doesn't set it sees no change:

```yaml
alerting:
  rules:
    enabled: true
    datasource: ""        # uid of the data source the metrics rules query, defaults to datasources.default
    logsDatasource: loki  # uid of the Loki data source the logs rules query, "" leaves them out
    folder: Kubernetes    # the Grafana folder the rule group is in
    group: kubernetes
    interval: 1m          # how often the rules are evaluated
    noDataState: OK
    execErrState: Error
    labels: {}            # added to every rule, e.g. team: platform
    disabled: []          # rule names to leave out, e.g. [KubeJobFailed]
    logs:                 # the logs rules' thresholds
      errors:             # KubePodLogErrors
        window: 5m        # the period lines are counted over
        count: 10         # fires when a container logged more lines than this in window
        for: 5m           # for this long
      warnings:           # KubePodLogWarnings
        window: 5m
        count: 100
        for: 15m
```

**They work with VictoriaMetrics, Mimir or both.** The rules are Grafana's, not vmalert's, Mimir's or Loki's ruler, which are off, so they don't need any backend to evaluate rules. The metrics rules query one Prometheus type data source, the default, `datasources.default`, unless `datasource` names another. The otel gateway writes the same metric names and labels to both backends, see [Datasources](#datasources), so the same PromQL works on either. Rendering fails if that data source isn't provisioned, e.g. `datasources.mimir.enabled` is false, or isn't a Prometheus one, e.g. `loki`. If the data source gets no metrics, e.g. the default is Mimir but the gateway only writes to VictoriaMetrics, `KubernetesMetricsAbsent` fires. The logs rules, `KubePodLogErrors` and `KubePodLogWarnings`, query the Loki data source, `logsDatasource`, which must be a provisioned Loki one. Set it to `""` on a cluster without Loki, otherwise their queries fail and raise `DatasourceError` alerts.

**The rules** are in [`files/kubernetes-alert-rules.yaml`](grafana/files/kubernetes-alert-rules.yaml), based on the [kubernetes-mixin](https://github.com/kubernetes-monitoring/kubernetes-mixin)'s, on kube-state-metrics' series from otel-cluster, the kubelet's, cadvisor's and node-exporter's from otel-node, and the pods' logs in Loki:

| Rule | Fires when | For | Severity |
| --- | --- | --- | --- |
| KubePodCrashLooping | a container is in CrashLoopBackOff | 15m | warning |
| KubePodNotReady | a pod not owned by a Job is Pending, Unknown or Failed | 15m | warning |
| KubeContainerImagePullFailing | a container is in ErrImagePull or ImagePullBackOff | 10m | warning |
| KubeContainerOOMKilled | a container restarted in the last 10 minutes after it was OOMKilled | 0s | warning |
| KubeDeploymentReplicasMismatch | a Deployment has fewer available replicas than it wants | 15m | warning |
| KubeStatefulSetReplicasMismatch | a StatefulSet's ready replicas aren't the replicas it wants | 15m | warning |
| KubeDaemonSetRolloutStuck | a DaemonSet has fewer ready pods than it should schedule | 15m | warning |
| KubeJobFailed | a Job failed | 15m | warning |
| KubeNodeNotReady | a node isn't Ready | 15m | warning |
| KubePersistentVolumeFillingUp | a volume, not ReadOnlyMany, has less than 3% free | 1m | critical |
| KubePersistentVolumeClaimPending | a PersistentVolumeClaim is Pending | 15m | warning |
| KubePersistentVolumeErrors | a PersistentVolume is Failed or Pending | 5m | critical |
| KubeContainerCPUHigh | a container uses more than `resources.containerCPU.percent`, 75%, of its CPU limit | `resources.containerCPU.for`, 1m | warning |
| KubeContainerMemoryHigh | a container's working set is more than `resources.containerMemory.percent`, 70%, of its memory limit | `resources.containerMemory.for`, 1m | warning |
| KubeNodeCPUHigh | a node's CPUs are more than `resources.nodeCPU.percent`, 75%, busy, not idle | `resources.nodeCPU.for`, 1m | warning |
| KubeNodeMemoryHigh | a node uses more than `resources.nodeMemory.percent`, 70%, of its memory, MemTotal less MemAvailable | `resources.nodeMemory.for`, 1m | warning |
| KubePodLogErrors | a container logged more than `logs.errors.count`, 10, error, critical or fatal lines in `logs.errors.window`, 5m | `logs.errors.for`, 5m | warning |
| KubePodLogWarnings | a container logged more than `logs.warnings.count`, 100, warning lines in `logs.warnings.window`, 5m | `logs.warnings.for`, 15m | warning |
| FluxReconciliationFailure | a Flux object, not suspended, isn't Ready and had its Ready condition False in the last 30 minutes, from kube-state-metrics' `gotk_resource_info`, so it stays firing while a HelmRelease retries | 10m | warning |
| FluxReconciliationStuck | a Flux object, not suspended, has its Ready condition Unknown, reconciling | 30m | warning |
| ExternalSecretNotReady | an ExternalSecret or PushSecret has its Ready condition False, from kube-state-metrics' `externalsecrets_resource_info` | 15m | warning |
| KubernetesMetricsMissing | a cluster that sent kube-state-metrics' series in the last 3 hours has sent none for 5 minutes | 5m | critical |
| KubernetesMetricsAbsent | the data source has no kube-state-metrics series from any cluster | 10m | critical |

Each rule is Prometheus style, the way Grafana converts Prometheus rules: its query returns a series for each thing that's wrong, and the rule fires an alert for each, with the series' labels, once it has done so for the rule's pending period. Every query keeps the `cluster` label, so the notification policy routes the alert to the cluster's repository, except `KubernetesMetricsAbsent`'s, which goes to `alerting.github.default`'s. The rules name no contact point, so they rely on the notification policy: with the GitHub App, the contact points may not exist yet when the rules load. Each has `summary`, `description` and `runbook_url` annotations, the runbook being the kubernetes-mixin's, `https://runbooks.prometheus-operator.dev/runbooks/kubernetes/<name in lower case>`, which mac-k8s's `alert_issues.py` links, or this section for the rules the mixin doesn't have.

**Resource usage.** The container rules compare cadvisor's CPU usage, its rate over 2 minutes, the shortest with two of its samples scraped every 60s, and working set memory with kube-state-metrics' `kube_pod_container_resource_limits`, per container, as the kubelet enforces limits per container: CPU above the limit is throttled, memory above it is OOM killed. Containers without a limit aren't checked, the node rules catch them using too much. The node rules use node-exporter's `node_cpu_seconds_total` and `node_memory_*`, which otel-node scrapes when `platform.<platform>.nodeExporter.enabled` is true. They are warnings only, there are no critical ones. Each rule's threshold and pending period are `alerting.rules.resources.<containerCPU|containerMemory|nodeCPU|nodeMemory>.percent` and `.for`, e.g. for a cluster in pc-dae-gitops/aws-eks-voters' `target-cluster/apps/inputs/apps.yaml`, under the grafana release's values:

```yaml
alerting:
  rules:
    resources:
      containerMemory:
        percent: 85
        for: 5m
```

A description can use the query's value, `$values.A.Value`, e.g. the resource rules' `{{ with $values.A }}{{ humanizePercentage .Value }}{{ else }}an unknown share{{ end }}`. Keep the `with`: Grafana also expands annotations for a state with no values, e.g. at the first evaluations after it restarts or when a series goes missing, and `humanizePercentage $values.A.Value` then fails with `can't convert <nil> to float` and logs an error. The CI expands every annotation as Grafana does, with and without values, in [rules-template-test](rules-template-test/template_test.go).

A value you don't set keeps its default. Rendering fails if a `percent` isn't a whole number from 1 to 100, or a `for` isn't a duration. A rule in the rules file with `thresholds: resources.<name>` has `__PERCENT__`, `__RATIO__`, the percent divided by 100, and `__FOR__` replaced with them, and its `for` set.

**Logs.** Loki sets each line's `detected_level`, from its OTLP severity or, when it has none, from its text, e.g. `level=error` or `"level":"error"`. The logs rules count each container's error or warning lines over `logs.<errors|warnings>.window`, from Loki's `k8s_cluster_name`, `k8s_namespace_name`, `k8s_pod_name` and `k8s_container_name` labels, which they relabel as `cluster`, `namespace`, `pod` and `container`, so they route as the other rules do, and fire when there are more than `count` for `for`. The alert has those labels, so its issue's title names the cluster, namespace and pod, and its description names the container and says how many lines it logged. Its `logs_query` annotation is the LogQL query for the lines it counted, e.g. `{k8s_cluster_name="voters", k8s_namespace_name="apps", k8s_pod_name="web-5d9c7", k8s_container_name="web"} | detected_level=~"error|critical|fatal"`, to run in Grafana's Explore on the Loki data source. The alert doesn't include the lines themselves: Grafana's alert rules only see the query's count. A rule with `datasource: logs` in the rules file is a LogQL metric query on `logsDatasource`, and its `thresholds`, `logs.<name>`, names the `logs` values that replace `__WINDOW__`, `__COUNT__` and `__FOR__` in it and set its `for`. Rendering fails if a `window` or `for` isn't a duration, or a `count` isn't a whole number. The defaults are a starting point: a pod that logs errors as part of normal operation will fire `KubePodLogErrors`, raise its thresholds for a cluster, e.g. in pc-dae-gitops/aws-eks-voters' `target-cluster/apps/inputs/apps.yaml`, under the grafana release's `alerting.rules.logs`, or disable a rule with `disabled`.

**Flux.** The Flux rules use `gotk_resource_info`, which kube-state-metrics only exports with its custom resource state configuration for the Flux kinds, see [Flux's monitoring guide](https://fluxcd.io/flux/monitoring/metrics/), with `ready`, `suspended`, `name` and `exported_namespace` labels. The cluster's kube-state-metrics is deployed by its configuration repository, pc-dae-gitops/mac-k8s or pc-dae-gitops/aws-eks-voters, not by these charts. Without that configuration the rules never fire. otel-cluster's kube-state-metrics scrape sends the series to VictoriaMetrics and Mimir unchanged. Flux sends an event only when a reconciliation fails, so these rules catch an object that stays not Ready without one, e.g. a Kustomization waiting on `DependencyNotReady`: `FluxReconciliationFailure` fires after its Ready condition has been `False` for 10 minutes, and `FluxReconciliationStuck` after it has been `Unknown`, reconciliation in progress, for 30 minutes. A HelmRelease that keeps failing switches between `False`, after a failed upgrade is rolled back, and `Unknown`, `ProgressingWithRetry`, while helm-controller retries for up to the release's timeout. Each switch ends the series of the old `ready` value, so `FluxReconciliationFailure` counts an object that isn't `True` now and was `False` at any time in the last 30 minutes, `max_over_time(...[30m])`: it stays firing through the retries rather than resolving and firing again on each, and resolves as soon as the object is Ready, or 30 minutes after it was last `False`. Keep the window longer than the longest HelmRelease timeout plus the time it stays `False` between retries. The alert's `customresource_kind`, `namespace` and `name` labels name the object, `exported_namespace` relabelled as `namespace` when it is set, so the issue's title names its namespace and its summary names the object. Suspended objects aren't checked. To fix one, run `flux get all -A` or `kubectl describe` the object for its condition's reason and message, e.g. `DependencyNotReady`, `BuildFailed` or a failed health check, and its controller's logs.

**External Secrets.** `ExternalSecretNotReady` uses `externalsecrets_resource_info`, which kube-state-metrics only exports with a custom resource state configuration for External Secrets' kinds, like the Flux kinds' `gotk_resource_info`: metric name prefix `externalsecrets`, metric `resource_info`, an `Info` metric with `name` from `metadata.name`, and `exported_namespace`, `ready` and `reason` from `metadata.namespace` and the `Ready` condition's `status` and `reason`, for `ExternalSecret`, `external-secrets.io/v1beta1`, and `PushSecret`, `external-secrets.io/v1alpha1`, the versions External Secrets v0.12.1 serves. The cluster's configuration repository configures kube-state-metrics, and without that configuration the rule never fires. External Secrets' own `externalsecret_status_condition`, on its controller's metrics port, has no `reason`, and v0.12.1 has no PushSecret equivalent, only `pushsecret_reconcile_duration`, so the rule doesn't use them. An ExternalSecret that can't sync keeps its Secret's last value, and a PushSecret created by a Helm hook, e.g. the `serviceAccountTokens` PushSecrets, doesn't fail its release, so without this rule neither shows up anywhere but in its status. The alert's `kind`, `namespace`, `name` and `reason` labels name the object and its condition's reason, e.g. `SecretSyncedError` or `Errored`. To fix one, `kubectl describe` it for the condition's message, e.g. a 403 from Vault, and check its SecretStore and the external-secrets controller's logs.

**No data and errors.** A rule's query returns nothing when all is well, so `noDataState` is `OK`: `Alerting` would make every rule fire whenever nothing is wrong. Missing metrics are caught by `KubernetesMetricsMissing`, for one cluster, e.g. its collectors or kube-state-metrics are down, and `KubernetesMetricsAbsent`, for all of them, e.g. the data source isn't the one the gateway writes to. When either fires, check whether the otel gateway is refusing all data, see [A gateway that refuses all data](../otel/README.md#a-gateway-that-refuses-all-data). `KubernetesMetricsMissing` resolves 3 hours after the cluster stops, e.g. one that was removed. `execErrState` is `Error`, so a query that fails, e.g. the data source is down, raises a `DatasourceError` alert. It has no `cluster` label, so it goes to `alerting.github.default`'s repository.

**Adding a rule.** Add it to `files/kubernetes-alert-rules.yaml`, with `name`, `severity`, `for`, `expr`, `summary` and `description`, and `runbook` unless the mixin has one with its name, `thresholds: resources.<name>` for a rule with a configurable percentage, and `datasource: logs`, `thresholds: logs.<name>` and `logsQuery` for a LogQL rule. Its uid is `k8s-<name in lower case>`, at most 40 characters. Add series it should fire for, and some it shouldn't, to the end to end test in [`bin/ci-grafana-rules.sh`](../bin/ci-grafana-rules.sh), and raise the chart's version. The rules are rendered into the upstream chart's `grafana.alerting."rules.yaml"`, so rendering fails if that's already set. The upstream chart runs `tpl` on it, so `{{` is escaped as `{{"{{"}}`. Grafana reads a rule's annotations and queries without expanding `$VAR` environment variables, so `$labels` and `$A` aren't escaped.

[`bin/ci-grafana-rules.sh`](../bin/ci-grafana-rules.sh) checks them: the rendered `rules.yaml`'s structure and uids, that the metrics rules query the default data source, VictoriaMetrics or Mimir, or `datasource`, and the logs rules `logsDatasource`, that every query keeps `cluster`, that the `logs` and `resources` thresholds replace their rules' placeholders, and that invalid values fail. `promtool` parses every metrics query and annotation as a Prometheus rule. Then it renders the upstream chart and runs Grafana, the chart's `appVersion`, with its `rules.yaml`, VictoriaMetrics with sample kube-state-metrics, kubelet, cadvisor and node-exporter series for two clusters, and Loki, the loki chart's `appVersion`, with sample pod logs sent with OTLP. It checks through Grafana's API that every rule loads and evaluates without error, fires for the series it should, with the `cluster` label and its description rendered, and for no others.

## Service account tokens

`serviceAccountTokens` creates Grafana service accounts and their tokens, and keeps each token in a Kubernetes Secret. It can also push the token to Vault. It's built for the Claude agent's read-only Grafana MCP server, which needs a Viewer token. Before this, a human had to create that token in Grafana's UI for each cluster. It's off by default, so a cluster that doesn't set it sees no change:

```yaml
serviceAccountTokens:
  enabled: true
  secretStoreName: vault # the Vault-backed SecretStore in the release namespace, pc-dae-gitops gives every app namespace one
  accounts:
    - name: claude-agent # the Grafana service account
      role: Viewer # Viewer, Editor, Admin or None
      secretName: claude-grafana-viewer-token # the Kubernetes Secret in the release namespace
      secretKey: GRAFANA_SERVICE_ACCOUNT_TOKEN # the key in the Secret, and the property written to Vault
      remoteKey: apps/grafana/claude-grafana-viewer-token # the Vault path, relative to the store's KV mount, empty to not push
      secondsToLive: 0 # the token's lifetime, 0 never expires
```

[`files/service-account-tokens.py`](grafana/files/service-account-tokens.py) does the work. It uses only Python's standard library and runs on Python's official image, `serviceAccountTokens.image`. It logs in with the admin Secret, `grafana.admin.existingSecret`, or the upstream chart's `grafana` Secret when that's empty, and waits for `/api/health` to report the database ok. Then, for each account, it:

- finds the service account by name, or creates it, and sets its role and enables it if those have changed
- leaves the Secret alone if the token it holds still works and belongs to that service account, checked with `/api/user`
- otherwise creates a token named `<name>-<timestamp>-<random>`, writes it to the Secret, creating the Secret if needed, and deletes the account's other tokens

It's idempotent, and never prints a token.

**When it runs.** It runs in two ways:

- **A Helm `post-install,post-upgrade` hook Job**, `<release>-sa-tokens-hook`, so the tokens are made as soon as Grafana is ready. Grafana is deployed by its own HelmRelease, which may still be installing. So the hook waits at most `hookWaitSeconds`, 120 by default, and exits 0 if Grafana isn't ready or an account fails. It never fails the release.
- **A CronJob**, `<release>-sa-tokens`, every 30 minutes by default (`schedule`). It catches up after the hook, and recreates a token that was revoked in Grafana, has expired (`secondsToLive`), or was lost with Grafana's database. Without `grafana.persistence`, Grafana's database is lost each time its pod restarts. The CronJob's Job fails if Grafana isn't ready within `waitSeconds`, so a failed Job shows a real problem.

To make the tokens straight away, without waiting for the schedule, run `kubectl -n grafana create job --from=cronjob/grafana-sa-tokens grafana-sa-tokens-now`.

**Permissions.** The Job's ServiceAccount, `<release>-sa-tokens`, has a Role that can `get`, `update` and `patch` only the accounts' Secrets. It also needs `create` on Secrets, and Kubernetes can't limit `create` to resource names. The Secrets are created by the script, not by Helm, so uninstalling the chart leaves them in place.

**Vault.** Each account with a `remoteKey` gets an External Secrets Operator `PushSecret`, `external-secrets.io/v1alpha1`, named after its Secret. Every `pushRefreshInterval`, 5 minutes by default, it writes `{"<secretKey>": "<token>"}` to `remoteKey` with the `secretStoreName` SecretStore, with `updatePolicy: Replace` and `deletionPolicy: None`. That is the shape the claude-* runner sets' `envFromSecrets` reads. The PushSecret reports an error until the script has made the Secret. It reports `permission denied` until the store's Vault role has a policy that allows writing to that path. Meanwhile, the Secret still works in the release namespace.

The PushSecrets are Helm `post-install,post-upgrade` hooks, not release objects, so the release doesn't wait for them. Helm waits only for hook Jobs and Pods, and treats any other hook as ready once it's created. A PushSecret Vault refuses stays `Errored`, which kstatus reads as `InProgress`. As a release object, it would time out every upgrade and rollback of the chart, and block changes to Grafana's alert rules, dashboards and data sources. As a hook, the error shows only on the PushSecret itself, and on whatever reads the token from Vault, e.g. the runners' ExternalSecret. Each upgrade replaces the PushSecrets (`before-hook-creation`). If one is deleted, the next upgrade recreates it. Vault keeps the token either way, as `deletionPolicy` is `None`.

**Uninstalling.** Helm doesn't delete hooks on uninstall. A leftover PushSecret goes `Errored` once the release's SecretStore is gone, which fires `ExternalSecretNotReady` and fills external-secrets' logs with errors. So when any account has a `remoteKey`, the chart has a Helm `pre-delete` hook Job, `<release>-sa-tokens-cleanup`, that deletes the PushSecrets. It runs the same script with `DELETE_PUSHSECRETS`, the PushSecrets' names, and sends one `DELETE` per PushSecret to the Kubernetes API. The Role allows `delete` on those PushSecrets only, by name. The Job runs before Helm deletes the release's objects, so its ServiceAccount, Role, RoleBinding and ConfigMap still exist. It's best effort, because a failed `pre-delete` hook leaves the release `UninstallFailed`, which is worse than a leftover PushSecret. The script exits 0 when a PushSecret is already gone, or the API refuses, fails or can't be reached. The Job has `backoffLimit: 0` and `activeDeadlineSeconds: 120`. Deleting a PushSecret deletes no data, as `deletionPolicy` is `None`. If the Job doesn't run, e.g. the release is uninstalled with hooks disabled, run `kubectl -n <namespace> delete pushsecret -l app.kubernetes.io/component=service-account-tokens` to remove the PushSecrets.

This needs External Secrets Operator v0.9 or later, and the clusters run v0.12.1.

Rendering fails in these cases:

- `accounts` is empty.
- An account has no `name`, `secretName` or `secretKey`.
- An account's `role` isn't `Viewer`, `Editor`, `Admin` or `None`.
- Two accounts have the same name or Secret.
- A `secretName` or `secretKey` isn't valid.
- An account has a `remoteKey` but `secretStoreName` is empty.

[`bin/ci-grafana-tokens.sh`](../bin/ci-grafana-tokens.sh), run by `bin/ci-grafana.sh`, tests the feature:

- **Rendering.** With it off, nothing new is rendered. With it on, it checks the objects, the Role, the hook, the CronJob, the environment and the PushSecrets, that every PushSecret is a hook the release doesn't wait for, and that the `pre-delete` cleanup Job and the Role's `delete` rule are rendered only when an account has a `remoteKey`. It also checks that invalid values fail.
- **Validation.** It validates the objects with `kubeconform`, the PushSecret against External Secrets Operator v0.12.1's CRDs.
- **The script.** It runs the script against Grafana, the chart's `appVersion`, and a stub Kubernetes API, and checks that it:
  - waits for Grafana to start
  - gives up when Grafana doesn't start, and exits 0 as the hook
  - creates the service account and its token
  - leaves a working token alone
  - replaces an invalid token, a revoked token, another account's token and a missing Secret, deleting the old tokens
  - changes the role
  - fails, or exits 0 as the hook, when the Kubernetes API refuses
  - never prints a token
- **The cleanup.** It runs the script's `DELETE_PUSHSECRETS` mode against a stub Kubernetes API, and checks that it sends one `DELETE` per PushSecret, and exits 0 when a PushSecret is already gone (404), the API fails (500) or refuses (401), the API can't be reached, the input isn't valid or there is no ServiceAccount token.

## Chart dependencies

The chart doesn't list the upstream grafana chart as a dependency. Its `templates/release.yaml` renders a Flux HelmRepository and HelmRelease for it, called `<release>-upstream`, with the values under `grafana:` and the corporate environment settings, see [obs-lib](../lib/obs-lib/README.md). Installing the chart therefore needs Flux. The upstream chart version is set by `upstream.grafana`.

The chart depends on the `obs-lib` library chart. `charts/` and `Chart.lock` are excluded by `.gitignore`. To render the chart locally, run `helm dependency build grafana/grafana` first.

## Corporate environments

Set `global.corp` to use a mirror registry, an image pull secret, a proxy and additional root CAs. The proxy is used by Grafana and the download-dashboards init container, and the root CAs are trusted by Grafana, see [obs-lib](../lib/obs-lib/README.md). pc-dae-gitops sets them from the `cluster-config` ConfigMap.

## Deploying with pc-dae-gitops

Add a `grafana` app in the `grafana` namespace to `resource-descriptions/apps.yaml`, with the same `config` as the victoria-metrics app. In `mac-k8s`, add `local-cluster/apps/grafana` with the following:

- `source/`: a copy of `local-cluster/apps/otel/source`.
- `kustomization.yaml`, listing `release.yaml`.
- `release.yaml`:

```yaml
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: grafana
  namespace: ${nameSpace}
spec:
  interval: 1m
  timeout: 5m
  targetNamespace: ${nameSpace}
  install:
    remediation:
      retries: -1
  upgrade:
    remediation:
      retries: -1
      remediateLastFailure: true
  chart:
    spec:
      chart: ./grafana/grafana
      sourceRef:
        kind: GitRepository
        name: observability
        namespace: ${nameSpace}
  valuesFrom:
    - kind: ConfigMap
      name: grafana-values
      valuesKey: values.yaml
      optional: true
  values:
    grafana:
      ingress:
        enabled: true
        ingressClassName: nginx
        annotations:
          cert-manager.io/cluster-issuer: local-ca-issuer
        hosts:
          - grafana.${dnsSuffix}
        tls:
          - secretName: grafana-tls
            hosts:
              - grafana.${dnsSuffix}
```

On EKS, use `ingressClassName: alb` with the AWS Load Balancer Controller annotations, and leave out the cert-manager annotation.

## Verification

The chart was installed with `helm install` on a two-node Kind v0.33.0 cluster (Kubernetes v1.37.0, arm64). The cluster also had the victoria-metrics and loki charts, kube-state-metrics, node-exporter, and the otel-node, otel-cluster and otel-gateway charts from this repository with the VictoriaMetrics and Loki targets enabled. The test confirmed that:

- all 11 dashboards load into the Kubernetes, OpenTelemetry and VictoriaMetrics folders, and Grafana logs no errors
- panels with data, with the dashboard queries run against the stored data:

  | Dashboard | Panels with data |
  | --- | --- |
  | API Server | 12/12 |
  | CoreDNS | 13/14 |
  | Global | 23/26 |
  | Namespaces | 19/25 |
  | Nodes | 31/35 |
  | Pods | 22/25 |
  | Node Exporter Full | 103/125 |
  | VictoriaMetrics - single-node | 64/75 |
  | OpenTelemetry Collector | 15/41 |
  | Kubernetes / Logs | 3/3 |
  | Kubernetes / Events | 4/4 |

  The empty panels are for things that didn't happen on the test cluster, e.g. throttling, OOM kills and persistent volume usage, or that aren't collected, e.g. hardware sensors, traces and gRPC.
- a labelled ConfigMap from another namespace and a grafana.com dashboard, added as shown above, both load

It was also deployed by Flux on a pc-dae-gitops Kind cluster, with an nginx ingress and the admin login from a Vault ExternalSecret, and the otel-cluster collector scraping VictoriaMetrics, the operator and Loki. All 13 dashboards loaded. Run against the stored data, these queries returned data:

| Dashboard | Queries with data |
| --- | --- |
| Loki - ingestion and performance | 34/38, the others need discarded lines, recent queries or a queued query |
| VictoriaMetrics - single-node | 90/110 |
| VictoriaMetrics - operator | 25/29 |

EKS has not been tested.

## AI Generation Disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Co-authored. The Service account tokens section was drafted by the Claude agent for issue #61, and edited for issue #65, the PushSecrets as hooks, and issue #75, the pre-delete cleanup Job. The Flux alert rules' description was edited for issue #63. |
| AI Model | Claude Opus 5.5 (`claude-opus-5-5`) |
| AI Platform | Claude Code, the Claude agent's GitHub Actions workflow |
| Human Accountable | To be named by the pull request's approving reviewer |
| Date of Generation | 28 December 2026, edited 29 December 2026 and 31 December 2026 |
| Document Status | Draft v0.1 |
| Review Status | Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | The repository's maintainers and the operators of the pc-dae-gitops clusters, internal only |
| Personal Data | No |
| Known Limitations | The serviceAccountTokens feature was tested in CI against Grafana 13.2.3 and a stub Kubernetes API, not yet on a cluster. FluxReconciliationFailure's 30-minute window was tested in CI against sample series, not yet on a cluster. That the release doesn't wait for the PushSecret hooks was checked against Helm v4.2.4's and helm-controller v1.6.5's source and in rendering, not yet on a cluster. The pre-delete cleanup Job was tested in rendering and against a stub Kubernetes API, not yet with a real uninstall. EKS has not been tested. |

## Input Document Register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | Grafana chart: create service account tokens, e.g. the Claude agent's Viewer token, and push them to Vault (pc-dae/observability#61) | GitHub issue | Claude agent, raised from pc-dae-gitops/aws-eks-voters#330 | 28 December 2026 | Internal | The requirements for serviceAccountTokens |
| IDR-002 | Auto generate Grafana token for Claude (pc-dae-gitops/aws-eks-voters#330) | GitHub issue | pc-dae-gitops/aws-eks-voters | December 2026 | Internal | Why the token is needed |
| IDR-003 | The grafana chart, its values and CI scripts | Source code | pc-dae/observability | 28 December 2026 | Internal | The conventions followed |
| IDR-004 | The cluster's grafana namespace: its vault SecretStore and the PushSecret CRD | Kubernetes cluster state | k8s-paul-carlton-pauls-macbook-air, read only | 28 December 2026 | Internal | The SecretStore name and the PushSecret version |
| IDR-005 | Grafana's service account HTTP API | AI Training Data / General Knowledge | Grafana Labs, checked against Grafana 13.2.3 in CI | N/A | Public | The API calls the script makes |
| IDR-006 | FluxReconciliationFailure resolves and re-fires while a HelmRelease keeps failing (pc-dae/observability#63) | GitHub issue | Claude agent, raised from pc-dae-gitops/aws-eks-voters#389 | 29 December 2026 | Internal | The problem and the suggested change to the Flux rules |
| IDR-007 | pc-dae-gitops/aws-eks-voters HelmReleases' timeouts | Source code | pc-dae-gitops/aws-eks-voters | 29 December 2026 | Internal | The longest HelmRelease timeout, 20 minutes, which set the 30-minute window |
| IDR-008 | grafana chart: an unwritable serviceAccountTokens PushSecret fails the whole release's upgrade and rollback (pc-dae/observability#65) | GitHub issue | Claude agent, raised from pc-dae-gitops/aws-eks-voters#394 | 29 December 2026 | Internal | The problem and the suggested change |
| IDR-009 | Helm v4.2.4 `pkg/kube/statuswait.go` and helm-controller v1.6.5 `internal/action/wait.go`, https://github.com/helm/helm/blob/v4.2.4/pkg/kube/statuswait.go and https://github.com/fluxcd/helm-controller/blob/v1.6.5/internal/action/wait.go | Source code | Helm and Flux projects | 29 December 2026 | Public | That hooks other than Jobs and Pods aren't waited for |
| IDR-010 | The cluster's grafana HelmRelease and PushSecret | Kubernetes cluster state | k8s-paul-carlton-pauls-macbook-air, read only | 29 December 2026 | Internal | The failure and the helm-controller version |
| IDR-011 | grafana chart: delete the serviceAccountTokens hook PushSecrets on uninstall, with a pre-delete hook (pc-dae/observability#75) | GitHub issue | Claude agent, raised from pc-dae-gitops/aws-eks-voters#470 | 31 December 2026 | Internal | The problem and the suggested change |
