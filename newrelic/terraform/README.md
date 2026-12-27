> **Classification:** Internal
> **Document Status:** Draft v0.1
> **Review Status:** Unreviewed AI output

# New Relic dashboards and alerts

Terraform, for OpenTofu or Terraform, that creates dashboards, alert conditions and GitHub notifications in the New Relic account the otel gateways send to. They're the New Relic versions of the grafana chart's dashboards and alert rules. tofu-controller applies it as an app's `infra`, from the `Terraform` object in [`../flux`](../flux), see [Deploying](#deploying).

| File | Creates |
| --- | --- |
| [`dashboards.tf`](dashboards.tf) | The **OpenTelemetry collectors** and **Synthetic probes** dashboards |
| [`alerts.tf`](alerts.tf) | The **Kubernetes**, **Kubernetes platform** and **Synthetic probes** alert policies, and their NRQL alert conditions |
| [`notifications.tf`](notifications.tf) | A webhook destination, channel and workflow for each GitHub repository, which send the alerts as `repository_dispatch` events, as Grafana's GitHub contact points do |
| [`templates/github-payload.hbs`](templates/github-payload.hbs) | The webhook's payload template |

## Dashboards

Both dashboards have a **Cluster** variable, the `k8s.cluster.name` values to show. It shows all clusters by default.

**OpenTelemetry collectors**, from the metrics each collector scrapes from itself, `prometheus/self`. They're labelled with `otelcol_component` (`gateway`, `node`, `cluster`, `forwarder` or `vm_collector`) and `k8s.pod.name`:

| Page | Charts |
| --- | --- |
| Overview | Collectors reporting. Metric points and log records sent a minute. Send failures. Memory (RSS), CPU, Go heap and uptime for each collector pod |
| Exporters | For each exporter: bytes enqueued a minute (`otelcol_exporter_enqueue_size_bytes`), metric points and log records sent a minute, send failures a minute, queue size and the share of the queue used. Also a table of each queue's size, capacity and configured MiB a minute |
| Receivers | For each receiver: metric points accepted and refused a minute. Items into each processor a minute |

**Synthetic probes**, from the prober's `synthetic.cluster.probe.duration` and the gateways' canary metric. It shows each cluster's last outcome, last duration and the seconds since its last probe. It also has the share of probes that succeeded, probe durations, failed probes by outcome, and the canary gateways the prober discovers. See [synthetic/prober](../../synthetic/prober/README.md).

## Alert conditions

Each condition matches a rule in the grafana chart's [`kubernetes-alert-rules.yaml`](../../grafana/grafana/files/kubernetes-alert-rules.yaml): the same name, severity and pending period (`for`). The CPU and memory thresholds are the same defaults, and the `alerts.resources` variable sets them as `alerting.rules.resources` does. Each NRQL query is faceted by `k8s.cluster.name` and the attributes that say what's wrong. So each facet becomes a separate incident, as each series is a separate alert in Grafana. The PromQL labels become New Relic attributes, as otel-cluster's `transform/ksm` sets them:

| PromQL label | New Relic attribute |
| --- | --- |
| `cluster` | `k8s.cluster.name` |
| `namespace` | `k8s.namespace.name` |
| `pod` | `k8s.pod.name` |
| `container` | `k8s.container.name` |
| `node` | `k8s.node.name` |
| `deployment`, `statefulset`, `daemonset`, `job_name` | `k8s.deployment.name`, `k8s.statefulset.name`, `k8s.daemonset.name`, `k8s.job.name` |
| `persistentvolumeclaim`, `persistentvolume` | `k8s.pvc.name`, `k8s.volume.name` |

Some conditions use different metrics from their Grafana rule, because New Relic gets different data:

| Condition | Difference |
| --- | --- |
| `KubeNodeNotReady` | otel-cluster drops `kube_node_status_condition`'s zero values for New Relic. So this condition looks for a `Ready` condition whose status is `false` or `unknown`. |
| `KubePersistentVolumeFillingUp` | Uses kubeletstats' `k8s.volume.available` and `k8s.volume.capacity`, as New Relic doesn't get `kubelet_volume_stats_*`. `ReadOnlyMany` volumes aren't left out. |
| `KubeContainerCPUHigh` | Uses kubeletstats' `k8s.container.cpu_limit_utilization`. |
| `KubeNodeCPUHigh`, `KubeNodeMemoryHigh` | Use hostmetrics' `system.cpu.utilization` and `system.memory.utilization`, not node-exporter. Memory is the `used` share, which leaves out the page cache and buffers. |
| `KubernetesMetricsMissing`, `KubernetesMetricsAbsent` | Loss of signal conditions on `kube_pod_status_phase`, as New Relic doesn't get `kube_node_info`. A missing cluster's incident closes after 3 hours, like the Grafana rule's 3 hour lookback. `KubernetesMetricsAbsent` has no cluster, so it's in the **Kubernetes platform** policy. |
| `KubePodLogErrors`, `KubePodLogWarnings` | **Not created.** New Relic doesn't get the containers' logs, which go to Splunk and Loki. |

The **Synthetic probes** policy has two more conditions, which have no Grafana rule. The prober's README asks for them, because an unreachable cluster can't report its own failure:

- `SyntheticProbeMissing`: no probes from a cluster for 10 minutes.
- `SyntheticProbeFailing`: the prober reported failed or timed out probes in the last 5 minutes.

A facet that stops reporting closes its incident, e.g. when a pod is deleted, as a Grafana alert resolves when its series goes. Set `alerts.disabled` to leave conditions out, e.g. `["KubeJobFailed"]`. Set `alerts.synthetic = false` to leave out the synthetic conditions, or `alerts.enabled = false` to leave out all the alerts.

## Alerts to GitHub

New Relic can send alerts to the same targets as Grafana's GitHub contact points. For each `github.repositories` entry, New Relic gets:

- a webhook destination, which posts to `<apiUrl>/repos/<repository>/dispatches` with the token
- a channel, with [the payload](templates/github-payload.hbs)
- a workflow, which sends the channel the issues whose `k8s.cluster.name` is one of the entry's `clusters`

The `default` entry's workflow also gets the issues that no entry's clusters match, and those without a cluster, e.g. `KubernetesMetricsAbsent`'s. Each workflow sends a notification when an issue opens and when it closes.

The payload is the `repository_dispatch` event that pc-dae-gitops/mac-k8s's `alert-issues` action already reads from Grafana. It has `event_type: grafana-alert`, which the configuration repositories' alerts workflows accept. Its `client_payload` has the `alerts` list, and its `source` is `newrelic`. Each alert's fingerprint is the New Relic issue's ID, so the resolved alert closes the GitHub issue that the firing alert opened. Its labels are:

- `alertname`: the condition's name
- `cluster`, `namespace` and `pod`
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

The `Terraform` object sends the alerts to the cluster's configuration repository, its cluster-config's `${GitHubOrg}/${GitHubRepo}`, as the default entry. Set the secrets' environment variables in your bash profile, and `deploy-apps.sh` writes them to Vault:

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
| `dashboards_enabled` | `true` | Create the dashboards |
| `alerts` | see [`variables.tf`](variables.tf) | `enabled`, `disabled`, `runbookBaseUrl`, `synthetic`, and `resources`' `containerCPU`, `containerMemory`, `nodeCPU` and `nodeMemory`, each with a `percent` and a `duration` in seconds, a multiple of 60 |
| `github` | off | `enabled`, `apiUrl`, `eventType`, `repositories` (each with a `name`, a `repository` and its `clusters`) and `default` |
| `github_token` | `""` | The token for `repository_dispatch`, sensitive |

## Testing

`bin/ci-newrelic.sh` runs these checks in CI whenever `newrelic/terraform`, `newrelic/flux` or the script changes:

- `tofu fmt`, `validate` and `tofu test`, with OpenTofu 1.12.1, the version tofu-controller 0.16.5's runner has. [`tests/main.tftest.hcl`](tests/main.tftest.hcl) mocks the New Relic provider. It checks the conditions, policies, dashboards and workflows that the variables make, and that the validations reject bad values.
- [`tests/payload`](tests/payload/payload.test.mjs) renders the payload template with Handlebars and New Relic's `json`, `escape` and `eq` helpers, for firing, resolved and untagged issues. It checks that the result is the event `alert_issues.py` reads.
- It renders [`../flux`](../flux) and validates it with kubeconform, against tofu-controller's and External Secrets Operator's CRDs.

Run it locally with `bin/ci-newrelic.sh`.

### Known limitations

- **Not yet applied to a New Relic account.** The CI checks the Terraform and the payload's shape, but not the NRQL, which only New Relic can check. A first `tofu plan` and apply will find any rejected query or field. Then check that each dashboard chart shows data.
- **The workflows' cluster filter** uses `accumulations.tag.k8s.cluster.name`. Check it against a real issue's payload in New Relic: open the issue, then use the button at the top that shows its payload. Check the `rawTag` keys the payload's labels come from in the same way.
- **New Relic must be receiving the data.** Both voters clusters' otel apps set `otelNewRelic: "false"`, so the dashboards and conditions have no data until a cluster's gateway sends to New Relic.
- `KubeContainerMemoryHigh` divides cAdvisor's working set by kube-state-metrics' memory limit. That only works if both metrics have the same `k8s.*` attributes in New Relic.

## AI Generation Disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Drafted |
| AI Model | Claude Opus 5.5 (`claude-opus-5-5`) |
| AI Platform | Claude Code, in the repository's Claude agent GitHub Actions workflow |
| Human Accountable | Paul Carlton, the issue's author, to confirm on review |
| Date of Generation | 23 December 2026 |
| Document Status | Draft v0.1 |
| Review Status | Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | The observability platform's maintainers, internal only |
| Personal Data | No |
| Known Limitations | See [Known limitations](#known-limitations). It hasn't been applied to a New Relic account, and the NRQL, workflow filters and payload variables follow New Relic's documentation but haven't been checked against live data. |

## Input Document Register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | pc-dae/observability issue #33, New Relic Dashboards and Alerts | Conversation | Paul Carlton | 23 December 2026 | Internal | The requirements |
| IDR-002 | `grafana/grafana/files/kubernetes-alert-rules.yaml` and `values.yaml` `alerting.rules` | Source code | pc-dae/observability | 23 December 2026 | Internal | The rules the conditions copy, and their thresholds |
| IDR-003 | `grafana/README.md`, Alerts to GitHub, and `files/github-dispatch-payload.tmpl` | Documentation | pc-dae/observability | 23 December 2026 | Internal | Grafana's GitHub contact points, which the notifications copy |
| IDR-004 | `otel/gateway`, `otel/cluster` and `otel/node` config templates | Source code | pc-dae/observability | 23 December 2026 | Internal | The metrics and attributes New Relic gets |
| IDR-005 | `grafana/grafana/dashboards/opentelemetry/collector-health.json` and `synthetic-probes.json` | Source code | pc-dae/observability | 23 December 2026 | Internal | The Grafana dashboards these dashboards follow |
| IDR-006 | `synthetic/prober/README.md` and `internal/probe/probe.go` | Source code | pc-dae/observability | 23 December 2026 | Internal | The probe metric's name and attributes, and the conditions it asks for |
| IDR-007 | `.github/actions/alert-issues/alert_issues.py` | Source code | pc-dae-gitops/mac-k8s | 23 December 2026 | Internal | The payload the alerts workflow parses |
| IDR-008 | `local-cluster/resourcesets/apps.yaml` and README, App infrastructure | Source code | pc-dae-gitops/mac-k8s | 23 December 2026 | Internal | How an app's `infra` is applied |
| IDR-009 | `local-cluster/apps/inputs/apps.yaml` and `local-cluster/flux/cluster-config.yaml` | Configuration | pc-dae-gitops/aws-eks-voters | 23 December 2026 | Internal | The apps and cluster-config the app uses |
| IDR-010 | `infra/aws/flux` | Source code | pc-dae-voters/voters | 23 December 2026 | Internal | An example of an app's `Terraform` objects and `tf-vars` ExternalSecret |
| IDR-011 | terraform-provider-newrelic resource documentation, https://github.com/newrelic/terraform-provider-newrelic/tree/main/website/docs/r | Web page | New Relic | 23 December 2026 | Public | The resources' arguments |
| IDR-012 | Message templates, https://docs.newrelic.com/docs/alerts/get-notified/message-templates/ | Web page | New Relic | 23 December 2026 | Public | The payload template's syntax and helpers |
| IDR-013 | Migration to workflows, https://docs.newrelic.com/docs/alerts/get-notified/migration-to-workflows/ | Web page | New Relic | 23 December 2026 | Public | The workflow template variables |
| IDR-014 | tofu-controller v0.16.5 chart and `runner.Dockerfile`, https://github.com/flux-iac/tofu-controller | Web page | flux-iac | 23 December 2026 | Public | The `Terraform` CRD and the runner's OpenTofu version |
| IDR-015 | AI Training Data / General Knowledge | AI Training Data / General Knowledge | Anthropic | n/a | n/a | NRQL, Terraform and Handlebars |
