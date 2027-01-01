> **Classification:** Internal
> **Document Status:** Draft v0.4
> **Review Status:** Unreviewed AI output

# New Relic dashboards and alerts

Terraform, for OpenTofu or Terraform, that creates dashboards, alert conditions and GitHub notifications in the New Relic account the clusters send to. They're the New Relic versions of the grafana chart's dashboards and alert rules. tofu-controller applies it as an app's `infra`, from the `Terraform` object in [`../flux`](../flux), see [Deploying](#deploying).

| File | Creates |
| --- | --- |
| [`dashboards.tf`](dashboards.tf) | The **Kubernetes**, **Voters APM**, **OpenTelemetry collectors** and **Synthetic probes** dashboards |
| [`alerts.tf`](alerts.tf) | The alert policies, see [Alert conditions](#alert-conditions), and their NRQL alert conditions |
| [`notifications.tf`](notifications.tf) | A webhook destination and channel for each GitHub repository, and a workflow for each repository and route, which send the alerts as `repository_dispatch` events, as Grafana's GitHub contact points do |
| [`templates/github-payload.hbs`](templates/github-payload.hbs) | The webhook's payload template |

## Sources

`sources` says which Kubernetes data the account gets, and so which conditions and dashboards there are:

| Source | Data | Conditions | Dashboard |
| --- | --- | --- | --- |
| `nr-agent`, the default | The New Relic Kubernetes agent, the [`nr-agent`](../nr-agent) chart's nri-bundle: its `K8s*Sample` events, its containers' logs and its nri-prometheus' Flux and External Secrets status metrics | The **Kubernetes**, **Kubernetes platform** and **Kubernetes logs** policies | **Kubernetes** |
| `otel` | The otel collectors, with the otel gateway's `targets.newrelic`, `otelNewRelic` in pc-dae-gitops | The **Kubernetes (otel)** and **Kubernetes platform (otel)** policies | **OpenTelemetry collectors** |

Set `sources = ["nr-agent", "otel"]` for both. Each source then has its own conditions, with the same names, in its own policies. A problem both sources see opens two New Relic issues, and so two GitHub issues, one from each. Use both while you compare them, and drop one once you've chosen.

Two more sets don't depend on `sources`:

- `apm`, on by default: the **APM** policy and the **Voters APM** dashboard, for the voters apps' New Relic Java agent, `votersNewRelic` in the voters repository, see [APM](#apm).
- `synthetic`, off by default: the **Synthetic probes** policy and dashboard. They need the [synthetic prober](../../synthetic/prober/README.md) and the otel gateways it probes.

## Dashboards

Each dashboard has a variable, the clusters, or for **Voters APM** the apps, to show. It shows all of them by default.

**Kubernetes**, for `nr-agent`, from nri-kubernetes' `K8sNodeSample`, `K8sPodSample`, `K8sContainerSample`, `K8sVolumeSample`, `K8sDeploymentSample`, `K8sStatefulsetSample`, `K8sDaemonsetSample`, `K8sPersistentVolumeSample` and `K8sPersistentVolumeClaimSample` events, the `gotk_resource_info` and `externalsecrets_resource_info` metrics, and the containers' `Log` lines. It replaces Grafana's Kubernetes views:

| Page | Charts |
| --- | --- |
| Overview | Nodes and those not ready, pods by status, containers waiting, container restarts in the last hour, and tables of the pods not running and the containers waiting, with their reason |
| Nodes | Each node's CPU and memory working set as a share of its allocatable, root file system used, running pods, and a table of the nodes now |
| Pods | Pods by status, container restarts, the containers using the most of their CPU and memory limits, and the Deployments, StatefulSets and DaemonSets missing pods |
| Volumes | The PersistentVolumeClaims' volumes' used space, now and over time, and the PersistentVolumes and claims that aren't `Bound` |
| Flux and secrets | The Flux objects and the ExternalSecrets and PushSecrets that aren't Ready, and the Flux objects by Ready status |
| Logs | Error lines a minute by namespace, the containers logging errors, and all lines a minute by namespace |

**Voters APM**, for `apm`, from the Java agent's `Transaction` and `TransactionError` events: throughput, error rate, the web transactions' 95th percentile and average response time, the slowest transactions, the errors, and database and external call time.

**OpenTelemetry collectors**, for `otel`, from the metrics each collector scrapes from itself, `prometheus/self`. They're labelled with `otelcol_component` (`gateway`, `node`, `cluster`, `forwarder` or `vm_collector`) and `k8s.pod.name`:

| Page | Charts |
| --- | --- |
| Overview | Collectors reporting. Metric points and log records sent a minute. Send failures. Memory (RSS), CPU, Go heap and uptime for each collector pod |
| Exporters | For each exporter: bytes enqueued a minute (`otelcol_exporter_enqueue_size_bytes`), metric points and log records sent a minute, send failures a minute, queue size and the share of the queue used. Also a table of each queue's size, capacity and configured MiB a minute |
| Receivers | For each receiver: metric points accepted and refused a minute. Items into each processor a minute |

**Synthetic probes**, for `synthetic`, from the prober's `synthetic.cluster.probe.duration` and the gateways' canary metric. It shows each cluster's last outcome, last duration and the seconds since its last probe. It also has the share of probes that succeeded, probe durations, failed probes by outcome, and the canary gateways the prober discovers. See [synthetic/prober](../../synthetic/prober/README.md).

## Alert conditions

Each Kubernetes condition matches a rule in the grafana chart's [`kubernetes-alert-rules.yaml`](../../grafana/grafana/files/kubernetes-alert-rules.yaml): the same name, severity and pending period (`for`), so `alert_issues.py` and the runbooks match them. The CPU and memory thresholds are the same defaults, and the `alerts.resources` variable sets them as `alerting.rules.resources` does. `alerts.logs` sets the log conditions' thresholds as `alerting.rules.logs` does. Each NRQL query is faceted by the cluster and the attributes that say what's wrong. So each facet becomes a separate incident, as each series is a separate alert in Grafana.

The PromQL labels become each source's attributes:

| PromQL label | `nr-agent` attribute | `nr-agent` logs attribute | `otel` attribute |
| --- | --- | --- | --- |
| `cluster` | `clusterName` | `cluster_name` | `k8s.cluster.name` |
| `namespace` | `namespaceName` | `namespace_name` | `k8s.namespace.name` |
| `pod` | `podName` | `pod_name` | `k8s.pod.name` |
| `container` | `containerName` | `container_name` | `k8s.container.name` |
| `node` | `nodeName` | | `k8s.node.name` |
| `deployment`, `statefulset`, `daemonset`, `job_name` | `deploymentName`, `statefulsetName`, `daemonsetName`, `jobName` | | `k8s.deployment.name`, `k8s.statefulset.name`, `k8s.daemonset.name`, `k8s.job.name` |
| `persistentvolumeclaim`, `persistentvolume` | `pvcName`, `volumeName` | | `k8s.pvc.name`, `k8s.volume.name` |

The Flux and External Secrets conditions keep kube-state-metrics' labels, `customresource_kind`, `exported_namespace`, `name`, `ready` and `reason`, with `clusterName`.

| Condition | `nr-agent` | `otel` |
| --- | --- | --- |
| `KubePodCrashLooping`, `KubeContainerImagePullFailing` | `K8sContainerSample`'s `status` `Waiting` and its `reason` | `kube_pod_container_status_waiting_reason` |
| `KubePodNotReady` | `K8sPodSample`'s `status`, leaving out pods whose `createdKind` is `Job` | `kube_pod_status_phase` |
| `KubeContainerOOMKilled` | `K8sContainerSample`'s `restartCountDelta` when `lastTerminatedExitReason` is `OOMKilled` | `kube_pod_container_status_last_terminated_reason` and the restarts counter |
| `KubeDeploymentReplicasMismatch`, `KubeStatefulSetReplicasMismatch`, `KubeDaemonSetRolloutStuck` | `podsDesired` less `podsAvailable` or `podsReady` | kube-state-metrics' replicas metrics |
| `KubeJobFailed` | `K8sJobSample`'s `failed`, kube_job_failed's condition | `kube_job_failed` |
| `KubeNodeNotReady` | `K8sNodeSample`'s `condition.Ready` below 1 | A `Ready` condition whose status is `false` or `unknown`, as otel-cluster drops `kube_node_status_condition`'s zero values for New Relic |
| `KubePersistentVolumeFillingUp` | `K8sVolumeSample`'s `fsAvailableBytes` over `fsCapacityBytes`, for persistent volumes. Has no data on kind, see [Conditions without a Grafana rule](#conditions-without-a-grafana-rule) | kubeletstats' `k8s.volume.available` and `k8s.volume.capacity`, as New Relic doesn't get `kubelet_volume_stats_*`. In both, `ReadOnlyMany` volumes aren't left out |
| `KubePersistentVolumeClaimPending`, `KubePersistentVolumeErrors` | The `statusPhase` of `K8sPersistentVolumeClaimSample` and `K8sPersistentVolumeSample` | kube-state-metrics' phase metrics |
| `KubeContainerCPUHigh` | `cpuCoresUtilization`, a percentage of the limit | kubeletstats' `k8s.container.cpu_limit_utilization`, a ratio |
| `KubeContainerMemoryHigh` | `memoryWorkingSetBytes` over `memoryLimitBytes`, as a percentage | cAdvisor's working set over kube-state-metrics' memory limit |
| `KubeNodeCPUHigh`, `KubeNodeMemoryHigh` | `allocatableCpuCoresUtilization` and `allocatableMemoryUtilization`, the working set as a share of the allocatable memory | hostmetrics' `system.cpu.utilization` and `system.memory.utilization`, the `used` share. Both leave out the page cache and buffers |
| `KubePodLogErrors`, `KubePodLogWarnings` | The containers' `Log` lines, see [Log conditions](#log-conditions), in the **Kubernetes logs** policy | The `Log` lines the otel gateways send with `targets.newrelic.logs`, by their `severity.text` or a level in the line |
| `FluxReconciliationFailure`, `FluxReconciliationStuck`, `ExternalSecretNotReady` | `gotk_resource_info` and `externalsecrets_resource_info`, see [Flux and External Secrets](#flux-and-external-secrets) | Not created, the otel collectors don't send them to New Relic |
| `KubernetesMetricsMissing`, `KubernetesMetricsAbsent` | Loss of signal conditions on `K8sPodSample` | Loss of signal conditions on `kube_pod_status_phase`, as New Relic doesn't get `kube_node_info` |
| `KubeNodeDiskFillingUp`, `KubernetesLogsMissing` | `K8sNodeSample`'s `fsCapacityUtilization`, and a loss of signal condition on `Log`, see [Conditions without a Grafana rule](#conditions-without-a-grafana-rule) | Not created |

A missing cluster's `KubernetesMetricsMissing` incident closes after 3 hours, like the Grafana rule's 3 hour lookback. `KubernetesMetricsAbsent` has no cluster, so it's in each source's platform policy.

### Conditions without a Grafana rule

Two `nr-agent` conditions have no rule in the grafana chart. They cover gaps that Grafana's rules also have on kind:

- **`KubeNodeDiskFillingUp`**, in the **Kubernetes** policy, is critical when a node's filesystem, `K8sNodeSample`'s `fsCapacityUtilization`, is more than `alerts.resources.nodeDisk.percent` full, 85% by default, for its `duration`, 300 seconds by default. On kind, the PersistentVolumeClaims are local-path or hostPath volumes on the node's disk. The kubelet reports no volume stats for those, so `KubePersistentVolumeFillingUp` has no data there, as Grafana's rule has no `kubelet_volume_stats_*`. This condition covers them, as their space is the node's.
- **`KubernetesLogsMissing`**, in the **Kubernetes logs** policy, so it is routed by `cluster_name`, is a loss of signal condition on `Log`, faceted by `cluster_name`. It opens an incident when a cluster that sent logs sends none for 15 minutes, e.g. when newrelic-logging stops or its `logs.excludeLines` drops every line, as `KubePodLogErrors` and `KubePodLogWarnings` would then go quiet. Only warning and higher lines, and lines without a level, are sent. That is still about 2,700 lines an hour on the kind cluster, and in the 3 hours checked, no minute had none, so 15 minutes without a line means the logs have stopped. Like `KubernetesMetricsMissing`, its incident closes after 3 hours.

### Log conditions

`KubePodLogErrors` and `KubePodLogWarnings` count each container's error, critical and fatal lines, or warning lines, in a window, `alerts.logs.<errors|warnings>.window`, and fire when there are more than `count` in every window for `duration`: by default more than 10 error lines in 5 minutes for 5 minutes, and more than 100 warning lines in 5 minutes for 15 minutes, as the grafana chart's defaults. A line's level is its `level` attribute, when New Relic parses one out of a JSON line, or one in the line: `level=error`, `"level":"error"`, `[ERROR]` or ` ERROR `, in any case, as Loki's `detected_level` finds it. nr-agent's low data mode sends only the line, `message`, and the cluster, namespace, pod and container names.

nr-agent's `logs.excludeNamespaces` doesn't send the logs of `flux-system`, `arc-*`, `claude-*`, `cd-*`, the observability stack and the platform namespaces, e.g. `kube-system`, `cert-manager`, `external-secrets`, `vault` and `traefik`. Grafana's rules cover them today, these conditions don't. To have the same coverage, a cluster removes the namespaces it wants from its nr-agent HelmRelease's `logs.excludeNamespaces`, e.g. in its configuration repository's apps.yaml values for the app:

```yaml
logs:
  excludeNamespaces: [kube-public, kube-node-lease, newrelic, nr-otel, otel, grafana, loki, mimir, victoria-metrics]
```

Each namespace added sends all its lines but debug and trace ones to New Relic, so check the ingest it adds, see [Sending less data](../README.md#sending-less-data). Flux's own failures also reach GitHub as Flux alerts and through `FluxReconciliationFailure`, without its logs.

### App log conditions

`KubePodLogErrors` needs more than 10 error lines in 5 minutes, for 5 minutes, but one error from some apps matters on its own. For each app in `alerts.appLogs`, a `name` and a `namespace`, each source gets two warning conditions on that namespace's `Log` lines. They're in the source's log policy, **Kubernetes logs** for `nr-agent` and **Kubernetes (otel)** for `otel`, so they're routed by the cluster like `KubePodLogErrors`:

- **`<name>Errors`** fires on one `ERROR` or `CRITICAL` line in a 5 minute window. That's the line's `level` attribute, or `severity.text` for `otel`, when it has one, e.g. from a JSON line New Relic parsed, or the level in Python logging's default text format, `<date> <time>,<ms> ERROR <logger>: <message>`, or in a JSON line's `"level"`.
- **`<name>Tracebacks`** fires on one traceback in a 5 minute window: a line with an `exception` attribute, a JSON line's `"exception"`, or a text-format line starting with `Traceback (most recent call last)`.

Both are faceted by the cluster, namespace, pod and container, so each container gets its own incident. The incident closes once a window has no matching lines, about 10 minutes after the last one, and the alerts workflow then closes its issue. Each app's `runbook` is the runbook URL, this section by default. An app's name can't make a built-in condition's name, e.g. `KubePodLog` would make `KubePodLogErrors`; the plan fails if it does. Leave a condition out with `alerts.disabled`, e.g. `["ClaudeOrchestratorTracebacks"]`.

[`../flux/terraform.yaml`](../flux/terraform.yaml) sets `alerts.appLogs` to the Claude orchestration server. On a cluster that doesn't run it, the conditions have no lines to match, so they never fire.

#### The Claude orchestrator

`ClaudeOrchestratorErrors` and `ClaudeOrchestratorTracebacks` cover the Claude orchestration server, the `claude-orchestrator` app in the `claude-orchestrator` namespace, from pc-dae-gitops/mac-k8s. It logs an error when something unexpected happens, e.g. a poll raised an exception or a merge gave up. From image 0.20.0, it logs one JSON object per line, `LOG_FORMAT=json`, with `time`, `level`, `logger`, `message`, an `event` on warnings and errors, e.g. `poll_exception`, `merge_give_up`, `github_error` or `kube_error`, and the traceback in `exception`. Older images log text in Python logging's default format, `<date> <time>,<ms> <LEVEL> <logger>: <message>`, e.g. `2026-12-31 17:35:45,971 ERROR claude_orchestrator: poll failed`, with the traceback on the lines after it.

To find the cause:

1. Read its log around the time the alert fired: `kubectl logs -n claude-orchestrator statefulset/claude-orchestrator --since=1h`, or `--previous` if the pod restarted. In New Relic: `FROM Log SELECT message, event, exception WHERE namespace_name = 'claude-orchestrator' AND cluster_name = '<cluster>' SINCE '<time it fired>' LIMIT 100`.
2. Group the error and warning lines by `event`, e.g. `kubectl logs -n claude-orchestrator statefulset/claude-orchestrator --since=1h | jq -r 'select(.level == "ERROR" or .level == "WARNING") | .event' | sort | uniq -c`, to see whether it's one failure or many, and when it started.
3. Find the code that logs the `event` or message, and the line in `exception`'s traceback, in pc-dae-gitops/mac-k8s's [`images/claude-orchestrator`](https://github.com/pc-dae-gitops/mac-k8s/tree/main/images/claude-orchestrator). Check what it was calling at the time, e.g. GitHub's API status or the cluster's API server for `github_error` and `kube_error`.
4. If it's a bug in the orchestrator, fix it in pc-dae-gitops/mac-k8s, or raise an issue there. If it was a one-off, e.g. GitHub was briefly unavailable, say so on the alert's issue.

### Flux and External Secrets

`FluxReconciliationFailure`, `FluxReconciliationStuck` and `ExternalSecretNotReady` use kube-state-metrics' custom resource state metrics, `gotk_resource_info` and `externalsecrets_resource_info`, that pc-dae-gitops/mac-k8s's kube-state-metrics exports, see its README. nr-agent's nri-prometheus scrapes them from `kube-state-metrics.kube-system.svc:8080`, only them, and adds `clusterName`, see [nr-agent](../README.md#what-nr-agent-deploys). Suspended Flux objects aren't checked.

A HelmRelease that keeps failing switches its Ready condition between `False` and `Unknown` while helm-controller retries. Grafana's rule looks back 30 minutes for `False`. New Relic can't do that in a 60 second window, so `FluxReconciliationFailure` uses 10 minute windows: an object is failing in a window if its Ready was `False` at any time in it, and the condition fires after one such window. Its incident stays open through the retries, and closes after a window without `False`, 10 to 20 minutes after the object is Ready, where Grafana's resolves at once.

### APM

The **APM** policy's conditions are on the voters apps' `Transaction` events, the `apm.apps`, `voters-api` and `sim-api`, the Java agent's `NEW_RELIC_APP_NAME`s. Each is faceted by `appName` and `tags.namespace`, the namespace the voters repository's `deploy/tracing` sets in `NEW_RELIC_LABELS`:

| Condition | Severity | Fires when |
| --- | --- | --- |
| `ApmErrorRateHigh` | warning | More than `apm.errorRate.percent`, 5%, of an app's transactions fail for `duration`, 5 minutes |
| `ApmResponseTimeHigh` | warning | An app's web transactions' 95th percentile response time is above `apm.responseTime.seconds`, 2, for 5 minutes |
| `ApmThroughputLow` | critical | An app has fewer than `apm.throughput.perMinute`, 1, transactions a minute for `duration`, 10 minutes, or none, a loss of signal incident, which closes after 3 hours, e.g. for an app that was removed |

They have no Grafana rule. Their issues have no cluster, so they go to `github.default`'s repository.

### Synthetic probes

The **Synthetic probes** policy, with `synthetic = true`, has two conditions, which have no Grafana rule. The prober's README asks for them, because an unreachable cluster can't report its own failure:

- `SyntheticProbeMissing`: no probes from a cluster for 10 minutes.
- `SyntheticProbeFailing`: the prober reported failed or timed out probes in the last 5 minutes.

A facet that stops reporting closes its incident, e.g. when a pod is deleted, as a Grafana alert resolves when its series goes. Set `alerts.disabled` to leave conditions out of every source, e.g. `["KubeJobFailed"]`, `apm.enabled = false` to leave out the APM conditions and dashboard, or `alerts.enabled = false` to leave out all the alerts.

## Alerts to GitHub

New Relic can send alerts to the same targets as Grafana's GitHub contact points. For each `github.repositories` entry, New Relic gets:

- a webhook destination, which posts to `<apiUrl>/repos/<repository>/dispatches` with the token
- a channel, with [the payload](templates/github-payload.hbs)
- a workflow for each route, which sends the channel the route's issues whose cluster is one of the entry's `clusters`

Each source tags its issues with its own cluster attribute, and a workflow can only filter on one, so there's a route for each, named in the workflow, `github-<entry>-<route>`:

| Route | Policies | Cluster tag |
| --- | --- | --- |
| `nr-agent` | Kubernetes, Kubernetes platform, APM | `clusterName` |
| `logs` | Kubernetes logs | `cluster_name` |
| `otel` | Kubernetes (otel), Kubernetes platform (otel), Synthetic probes | `k8s.cluster.name` |

The `default` entry's workflows also get the issues that no entry's clusters match, and those without a cluster, e.g. `KubernetesMetricsAbsent`'s and the APM conditions'. Each workflow sends a notification when an issue opens and when it closes. An entry's `clusters` are the cluster names nr-agent's `global.cluster` and the otel collectors are given, the same name in both.

The payload is the `repository_dispatch` event that pc-dae-gitops/mac-k8s's `alert-issues` action already reads from Grafana. It has `event_type: grafana-alert`, which the configuration repositories' alerts workflows accept. Its `client_payload` has the `alerts` list, and its `source` is `newrelic`. Each alert's fingerprint is the New Relic issue's ID, so the resolved alert closes the GitHub issue that the firing alert opened. Its labels are:

- `alertname`: the condition's name
- `cluster`, `namespace` and `pod`, from whichever source's attribute the issue has, see [Alert conditions](#alert-conditions): for the Flux and External Secrets conditions `namespace` is `exported_namespace`, and for the APM conditions `tags.namespace`
- `severity`: `critical` for a critical term, otherwise `warning`
- all of the incident's tags, which are its facets' attributes

Its annotations are the summary, description and runbook URL. Each New Relic issue is one GitHub issue, as the policies' incident preference is one issue per condition and facet.

There are two differences from Grafana:

- **The token.** New Relic stores the token in the destination and sends it with every notification. It can't refresh the GitHub App's installation tokens, which last an hour, as Grafana's External Secrets set-up does. So use a long-lived, fine-grained personal access token. Give it only Contents read and write on the configuration repositories, and rotate it as your policy requires.
- **Routing.** New Relic workflows can't match a regular expression, so there's no `clusterRegex`. List each entry's clusters instead.

GitHub notifications turn on when `github_token` is set, unless `github.enabled` is `false`.

## Deploying

### As an app with only `infra`

In a configuration repository's `local-cluster/apps/inputs/apps.yaml`, add an app whose `infra` is [`newrelic/flux`](../flux):

```yaml
      - name: newrelic
        namespace: newrelic
        source:
          sourceGitServer: github.com
          sourceGitHubOrg: pc-dae
          sourceGitHubRepo: observability
          sourceBranch: main
        infra:
          path: newrelic/flux
          # tofu-controller
          dependsOn:
            - tofu-controller
        secrets:
          tf-vars:
            account_id: ${NEWRELIC_ACCOUNT_ID}
            api_key: ${NEWRELIC_API_KEY}
            # Optional, turns on the alerts to GitHub
            github_token: ${NEWRELIC_GITHUB_TOKEN}
```

pc-dae-gitops/mac-k8s's apps ResourceSet creates two Kustomizations from this entry:

- the `newrelic-infra-source` GitRepository, `newrelic` in `flux-system`
- the `newrelic-infra` Kustomization, which applies [`../flux`](../flux): an ExternalSecret for the `tf-vars` secret, and the `newrelic-newrelic` `Terraform` object

The `Terraform` object sends the alerts to the cluster's configuration repository, its cluster-config's `${GitHubOrg}/${GitHubRepo}`, as the default entry. It sets `sources` from cluster-config's `newrelicSources`, `[nr-agent]` when it isn't set, e.g. `'[nr-agent, otel]'` for both, and `synthetic` from `newrelicSynthetic`, `false` when it isn't set. Set the secrets' environment variables in your bash profile, and `deploy-apps.sh` writes them to Vault:

| Variable | Value |
| --- | --- |
| `NEWRELIC_ACCOUNT_ID` | The New Relic account ID |
| `NEWRELIC_API_KEY` | A User API key, `NRAK-...`, of a user who can manage dashboards, alerts and workflows. The license key the gateways use won't do. |
| `NEWRELIC_GITHUB_TOKEN` | A fine-grained token with Contents read and write on the configuration repository |

tofu-controller keeps the state in the `tfstate-default-newrelic-newrelic` Secret in `flux-system`. Recreating the kind cluster loses it. Applying again would then create a second set of dashboards, policies and workflows. Delete the first set in New Relic first, or import it. Deleting the `Terraform` object destroys everything it created, as `destroyResourcesOnDeletion` is true. To remove the app, suspend the `newrelic-infra` Kustomization, delete the `Terraform` object, then delete the Kustomization.

### By hand

```bash
cd newrelic/terraform
export TF_VAR_account_id=<account ID> TF_VAR_api_key=NRAK-... TF_VAR_github_token=github_pat_...
tofu init
tofu plan -var 'github={repositories=[{name="aws-eks-voters",repository="pc-dae-gitops/aws-eks-voters"}],default="aws-eks-voters"}'
```

The state is local, in `terraform.tfstate`, which git ignores.

### Variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `account_id` | | The New Relic account |
| `api_key` | | A User API key, sensitive |
| `region` | `EU` | `EU` or `US` |
| `name_prefix` | `""` | Prefix for the dashboards', policies' and workflows' names |
| `sources` | `["nr-agent"]` | The Kubernetes data, `nr-agent`, `otel` or both, see [Sources](#sources) |
| `synthetic` | `false` | Create the synthetic prober's conditions and dashboard |
| `dashboards_enabled` | `true` | Create the dashboards |
| `alerts` | see [`variables.tf`](variables.tf) | `enabled`, `disabled`, `runbookBaseUrl`, `resources`' `containerCPU`, `containerMemory`, `nodeCPU`, `nodeMemory` and `nodeDisk`, each with a `percent` and a `duration` in seconds, a multiple of 60, `logs`' `errors` and `warnings`, each with a `count`, a `window` in seconds, a multiple of 60, and a `duration`, a multiple of its window, and `appLogs`, a list of apps, each with a `name`, a `namespace` and an optional `runbook`, see [App log conditions](#app-log-conditions) |
| `apm` | see [`variables.tf`](variables.tf) | `enabled`, `apps`, `errorRate`'s `percent`, `responseTime`'s `seconds` and `throughput`'s `perMinute`, each with a `duration` in seconds, a multiple of 60 |
| `github` | off | `enabled`, `apiUrl`, `eventType`, `repositories` (each with a `name`, a `repository` and its `clusters`) and `default` |
| `github_token` | `""` | The token for `repository_dispatch`, sensitive |

## Testing

`bin/ci-newrelic.sh` runs these checks in CI whenever `newrelic/terraform`, `newrelic/flux` or the script changes:

- `tofu fmt`, `validate` and `tofu test`, with OpenTofu 1.12.1, the version tofu-controller 0.16.5's runner has. [`tests/main.tftest.hcl`](tests/main.tftest.hcl) mocks the New Relic provider. It checks the conditions, policies, dashboards and workflows that each `sources` choice, both sources, `apm`, `synthetic` and the thresholds make, the routes' cluster tags, the apps' log conditions, and that the validations reject bad values.
- [`tests/payload`](tests/payload/payload.test.mjs) renders the payload template with Handlebars and New Relic's `json`, `escape` and `eq` helpers, for firing, resolved and untagged issues, and for each source's tags, nr-agent's, its logs', the Flux conditions' and the APM conditions'. It checks that the result is the event `alert_issues.py` reads, with the `cluster`, `namespace` and `pod` labels.
- It renders [`../flux`](../flux) and validates it with kubeconform, against tofu-controller's and External Secrets Operator's CRDs, checks the `sources` and `synthetic` defaults it substitutes, and that each `alerts.appLogs` runbook that links to this README links to a heading in it.

`bin/ci-nr-agent.sh` checks that nr-agent's nri-prometheus scrapes only kube-state-metrics, for the two status metrics.

Run it locally with `bin/ci-newrelic.sh`.

### Known limitations

- **Not yet applied to a New Relic account.** The CI checks the Terraform and the payload's shape, but not the NRQL, which only New Relic can check. A first `tofu plan` and apply will find any rejected query or field. Then check that each dashboard chart shows data. The nr-agent conditions' event types and attributes were checked against nri-kubernetes v4.8.0's source, the version nri-bundle 8.0.30 deploys, not against live data.
- **The workflows' cluster filters** use `accumulations.tag.<cluster attribute>`. Check them against a real issue's payload in New Relic: open the issue, then use the button at the top that shows its payload. Check the `rawTag` keys the payload's labels come from in the same way.
- **`tags.namespace`** is the APM conditions' second facet. If New Relic doesn't add the Java agent's labels to the `Transaction` events, it's empty, and the APM issues have no `namespace` label, only `appName`.
- **Log levels** in lines that aren't JSON are found with a regular expression, as nr-agent's low data mode sends no level. A line with the word error between spaces, e.g. ` no error found `, counts as an error line.
- **Both sources** open two issues for each problem both see, one from each.
- **The app log conditions on `otel`** match a JSON line's level and exception in `message` when New Relic hasn't parsed the line into attributes. No otel logs reach New Relic account 8638414 yet, so they haven't been checked against otel's data. The `nr-agent` ones were, see IDR-025.
- `otel`'s `KubeContainerMemoryHigh` divides cAdvisor's working set by kube-state-metrics' memory limit. That only works if both metrics have the same `k8s.*` attributes in New Relic.

## AI Generation Disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Drafted |
| AI Model | Claude Opus 5.5 (`claude-opus-5-5`) |
| AI Platform | Claude Code, in the repository's Claude agent GitHub Actions workflow |
| Human Accountable | Paul Carlton, to confirm on review |
| Date of Generation | 23 December 2026, revised 30 and 31 December 2026 and 1 January 2027 |
| Document Status | Draft v0.4 |
| Review Status | Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | The observability platform's maintainers, internal only |
| Personal Data | No |
| Known Limitations | See [Known limitations](#known-limitations). It hasn't been applied to a New Relic account, and the NRQL, workflow filters and payload variables follow New Relic's documentation and nri-kubernetes' source but haven't been checked against live data. |

## Input Document Register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | pc-dae/observability issue #69, New Relic alert conditions and dashboards on nr-agent's data, and Paul Carlton's comment asking for nr-agent, otel or both | Conversation | Claude agent, for pc-dae-gitops/aws-eks-voters#405, and Paul Carlton | 30 December 2026 | Internal | The requirements for the sources, nr-agent conditions, logs, Flux, APM and dashboards |
| IDR-022 | pc-dae/observability issue #71, New Relic node disk and logs-missing alert conditions | Conversation | Claude agent, for pc-dae-gitops/aws-eks-voters#405 | 31 December 2026 | Internal | The requirements for `KubeNodeDiskFillingUp` and `KubernetesLogsMissing` |
| IDR-024 | pc-dae/observability issue #77, New Relic alerts on the Claude orchestrator's errors and tracebacks, raised for pc-dae-gitops/mac-k8s#252 | Conversation | Claude agent, for pc-dae-gitops/mac-k8s#252 | 1 January 2027 | Internal | The requirements for the app log conditions and the orchestrator's runbook |
| IDR-025 | NRQL queries on New Relic account 8638414, the `claude-orchestrator` namespace's `Log` lines and attributes | Query results | New Relic, read-only | 1 January 2027 | Internal | Checked the app log conditions' queries are valid and match only the orchestrator's one real error and its traceback in the last 7 days |
| IDR-002 | pc-dae/observability issue #33, New Relic Dashboards and Alerts | Conversation | Paul Carlton | 23 December 2026 | Internal | The original requirements |
| IDR-003 | `grafana/grafana/files/kubernetes-alert-rules.yaml` and `values.yaml` `alerting.rules` | Source code | pc-dae/observability | 23 December 2026 | Internal | The rules the conditions copy, and their thresholds |
| IDR-004 | `grafana/README.md`, Alerts to GitHub, and `files/github-dispatch-payload.tmpl` | Documentation | pc-dae/observability | 23 December 2026 | Internal | Grafana's GitHub contact points, which the notifications copy |
| IDR-005 | `otel/gateway`, `otel/cluster` and `otel/node` config templates | Source code | pc-dae/observability | 23 December 2026 | Internal | The metrics and attributes New Relic gets |
| IDR-006 | `grafana/grafana/dashboards/opentelemetry/collector-health.json` and `synthetic-probes.json` | Source code | pc-dae/observability | 23 December 2026 | Internal | The Grafana dashboards these dashboards follow |
| IDR-007 | `synthetic/prober/README.md` and `internal/probe/probe.go` | Source code | pc-dae/observability | 23 December 2026 | Internal | The probe metric's name and attributes, and the conditions it asks for |
| IDR-008 | `.github/actions/alert-issues/alert_issues.py` | Source code | pc-dae-gitops/mac-k8s | 23 December 2026 | Internal | The payload the alerts workflow parses |
| IDR-009 | `local-cluster/resourcesets/apps.yaml` and README, App infrastructure | Source code | pc-dae-gitops/mac-k8s | 23 December 2026 | Internal | How an app's `infra` is applied |
| IDR-010 | `local-cluster/apps/inputs/apps.yaml` and `local-cluster/flux/cluster-config.yaml` | Configuration | pc-dae-gitops/aws-eks-voters | 23 December 2026 | Internal | The apps and cluster-config the app uses |
| IDR-011 | `infra/aws/flux` | Source code | pc-dae-voters/voters | 23 December 2026 | Internal | An example of an app's `Terraform` objects and `tf-vars` ExternalSecret |
| IDR-012 | terraform-provider-newrelic resource documentation, https://github.com/newrelic/terraform-provider-newrelic/tree/main/website/docs/r | Web page | New Relic | 23 December 2026 | Public | The resources' arguments |
| IDR-013 | Message templates, https://docs.newrelic.com/docs/alerts/get-notified/message-templates/ | Web page | New Relic | 23 December 2026 | Public | The payload template's syntax and helpers |
| IDR-014 | Migration to workflows, https://docs.newrelic.com/docs/alerts/get-notified/migration-to-workflows/ | Web page | New Relic | 23 December 2026 | Public | The workflow template variables |
| IDR-015 | tofu-controller v0.16.5 chart and `runner.Dockerfile`, https://github.com/flux-iac/tofu-controller | Web page | flux-iac | 23 December 2026 | Public | The `Terraform` CRD and the runner's OpenTofu version |
| IDR-016 | nri-kubernetes v4.8.0, `src/metric/definition.go` and `src/kubelet/metric/pods.go`, https://github.com/newrelic/nri-kubernetes | Source code | New Relic | 30 December 2026 | Public | The nr-agent events' types and attributes |
| IDR-017 | nri-prometheus v2.21.4, `internal/cmd/scraper/scraper.go` and `internal/integration/rules.go`, https://github.com/newrelic/nri-prometheus | Source code | New Relic | 30 December 2026 | Public | Static targets, `disable_autodiscovery`, `except` rules and the `clusterName` attribute |
| IDR-018 | nri-bundle 8.0.30 chart, newrelic-logging's `lowDataModeFilters`, https://helm-charts.newrelic.com | Helm chart | New Relic | 30 December 2026 | Public | The log lines' attributes |
| IDR-019 | pc-dae-gitops/mac-k8s README and `local-cluster/core/charts/k8s/kube-state-metrics` | Source code | pc-dae-gitops | 30 December 2026 | Internal | `gotk_resource_info` and `externalsecrets_resource_info` and the kube-state-metrics service |
| IDR-020 | pc-dae-voters/voters `deploy/tracing/kustomization.yaml` and `newrelic/newrelic.yml` | Source code | pc-dae-voters | 30 December 2026 | Internal | The Java agent's app names and labels |
| IDR-023 | NRQL queries on New Relic account 8638414, `K8sNodeSample`'s `fsCapacityUtilization` and `Log` counts by `cluster_name` | Query results | New Relic, read-only | 31 December 2026 | Internal | Checked both conditions' queries return data, and that the cluster's logs had no minute without a line in 3 hours |
| IDR-021 | AI Training Data / General Knowledge | AI Training Data / General Knowledge | Anthropic | n/a | n/a | NRQL, Terraform and Handlebars |
