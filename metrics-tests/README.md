> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNREVIEWED

# Metrics tests

Tests of the metrics the otel collectors send to New Relic and VictoriaMetrics, for the same entities, a host, a pod and a container. Each test is a panel of a New Relic UI page: its NRQL is the query behind the panel, and its MetricsQL is the VictoriaMetrics equivalent. `run-tests.py` runs them against New Relic, VictoriaMetrics or both, comparing the results, and can check them against values measured on the host by a privileged debug pod.

The Grafana dashboards in the New Relic Comparison folder use the same MetricsQL, one dashboard per page, see [newrelic-comparison](../grafana/newrelic-comparison/README.md).

## Pages

| Page | New Relic UI page | Entity | Tests | Grafana dashboard |
| --- | --- | --- | --- | --- |
| `pod_overview` | Kubernetes cluster explorer, pod overview | Pod | 17 | New Relic / Kubernetes Pod Overview |
| `container_overview` | Kubernetes cluster explorer, container overview | Container | 7 | New Relic / Container Overview |
| `container_metrics` | Kubernetes cluster explorer, container metrics | Container | 13 | New Relic / Container Metrics |
| `host_summary` | Infrastructure host summary | Host | 7 | New Relic / Host Summary |
| `host_metrics` | Infrastructure host summary, metrics | Host | 11 | New Relic / Host Metrics |
| `host_network` | Infrastructure host, network | Host | 8 | New Relic / Host Network |
| `host_processes` | Infrastructure host, processes | Host | 15 | New Relic / Host Processes |
| `host_storage` | Infrastructure host, storage | Host | 5 | New Relic / Host Storage |
| `host_system` | Infrastructure host, system | Host | 23 | New Relic / Host System |
| `k8s_node_overview` | Infrastructure host summary, Kubernetes node overview | Host | 18 | New Relic / Kubernetes Node Overview |
| `host_root_cause` | Host root cause analysis | Host | 5 | New Relic / Host Root Cause |
| `cluster` | Cluster checks | Cluster | 13 | New Relic / Kubernetes Cluster Overview |

The tests started as the New Relic regression tests' NRQL, which was captured from the New Relic UI's panels, converted to JSON with configurable entities.

## Files

| Path | Contents |
| --- | --- |
| `newrelic/<page>.json` | The page's tests: `id`, `title`, the `check`, its `args`, e.g. the field it reads and a range, and the `nrql`. `optional` marks tests that pass when neither backend has data, e.g. swap on a host without swap |
| `victoria-metrics/<page>.json` | For each test ID, the `metricsql`, or an object of MetricsQL by NRQL alias, the Grafana `unit`, `panel` and `legend`, a `tolerance` in percent with a `note` saying why, `compare: false` for a test whose two values are checked but not compared, with the reason in its `note`, or `unsupported` with the reason |
| `host/` | The host validation: the debug pod, `collect.sh` and `<page>.json`, see [host/README.md](host/README.md) |
| `run-tests.py` | The test runner |

NRQL placeholders are Python format fields, `{host}`, `{guid}`; MetricsQL placeholders are `$host`, `[$window]`, the same names as the Grafana dashboards' variables:

| Placeholder | Option | Default |
| --- | --- | --- |
| `{cluster}`, `$cluster` | `--cluster`, `CLUSTER_NAME` | `voters` |
| `{host}`, `{label}`, `$host` | `--host`, `HOST_NAME` | `ip-10-0-5-11.eu-west-1.compute.internal` |
| `{namespace}`, `$namespace` | `--namespace`, `OTEL_NAMESPACE` | `otel` |
| `{pod}`, `$pod` | `--pod`, `POD_NAME` | the node-collector pod on the host, found with `kubectl`, its name changes when the pods are replaced |
| `{container}`, `$container` | `--container`, `CONTAINER_NAME` | `otc-container` |
| `{net_if}`, `$net_if` | `--net-if`, `NET_IF` | `ens5` |
| `{mount_point}`, `$mount_point` | `--mount-point`, `MOUNT_POINT` | `/` |
| `{disk_mount_point}` | `--disk-mount-point`, `DISK_MOUNT_POINT` | `/sysroot`, otel-node sets `system.disk.io`'s mountpoint to it for New Relic |
| `{process_pid}`, `{read_process_pid}`, `{write_process_pid}`, `{fd_process_pid}`, `{threads_process_pid}` and their `$` forms | `--process-pid`, `PROCESS_PID`, for all of them | the host's busiest process by CPU, disk reads, disk writes, open file descriptors and threads, as the New Relic page's sections |
| `{guid}` | | the entity's New Relic `entity.guid`, found from the host, pod or container |
| `[$window]` | `--window`, `WINDOW_MINUTES` | `10` minutes, ending `--lag`, `LAG_MINUTES`, default 3 minutes ago, as New Relic's newest data arrives late |

## Running the tests

They need a New Relic User API key, `NRAK-...`, read only access is enough, from `NEW_RELIC_API_KEY`, `NEW_RELIC_ACCOUNT_ID` and `NEW_RELIC_REGION`, or the newrelic CLI's credentials file, `NEW_RELIC_CREDENTIALS`, default `data/.newrelic/credentials.json` in this repository, which isn't in git. VictoriaMetrics' URL is `--vm-url` or `VM_URL`, with its CA, `--ca` or `VM_CA`. `kubectl` uses `KUBECONFIG`, so point it at the cluster:

```bash
export KUBECONFIG=~/.kube/eks-voters.yaml
export VM_URL=https://victoria-metrics.<ingress domain>
export VM_CA=<cluster repository>/resources/CA.cer

python3 metrics-tests/run-tests.py --backend newrelic               # The New Relic tests
python3 metrics-tests/run-tests.py --backend victoria-metrics       # The VictoriaMetrics tests
python3 metrics-tests/run-tests.py                                  # Both, comparing their values
python3 metrics-tests/run-tests.py --page host_system,host_storage --verbose
python3 metrics-tests/run-tests.py --validate-host                  # Also compare with values measured on the host
```

Each backend's result must pass the test's check, e.g. a value of 0 or more or in a range. With both, their values must also be within the test's tolerance, 5% by default. `--verbose` prints every test, otherwise only the failures. `--fail-fast` stops at the first failure.

`--validate-host` needs the debug pod on the host, deploy it with `host/debug-pod.sh <node>` and delete it afterwards with `host/debug-pod.sh --delete`, see [host/README.md](host/README.md).

## Why New Relic and VictoriaMetrics can differ

The tests' notes say where a test's MetricsQL had to do something unusual to match New Relic's NRQL, in short:

- **New Relic stores counters as deltas, timestamped at the start of their interval.** VictoriaMetrics stores the counter, timestamped when it was read. Rates and increases use `offset -1m`, the collection interval, to line them up, and NRQL functions of a delta, e.g. `max()` or `latest()`, become `rollup_increase()` or `irate()` times the interval.
- **New Relic's newest datapoints arrive a minute or two late,** and its golden metrics later still, hence `--lag`.
- **A new counter,** e.g. a new pod's network interface, counts from its start in New Relic but from its first sample in VictoriaMetrics.
- **otel-node changes some metrics for New Relic's infrastructure UI:** free memory is every state but used, the softirq CPU state is dropped, a pod's filesystem usage is capacity minus available, and `system.disk.io`'s mountpoint is `/sysroot`. The MetricsQL does the same.
- **Minimums over the window,** e.g. readiness, are 0 when the pod or container started during the window, in both.
- **NRQL's `derivative()`** of a counter, the Host Processes page's I/O rates, is the slope of New Relic's per minute deltas. MetricsQL's `deriv()` of the per minute increase approximates it, but its minutes are aligned to the clock rather than the samples, so the two can differ, even in sign, and aren't compared. The counters are checked against the host.
- **Kubernetes events** are New Relic `OtlpInfrastructureEvent`s, and log records in Loki, so their tests are unsupported in VictoriaMetrics.
