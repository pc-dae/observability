> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNREVIEWED

# Host validation

`run-tests.py --validate-host` compares the tests' values with values measured on the node itself, by `collect.sh` run in a privileged debug pod on the node.

| File | Purpose |
| --- | --- |
| `debug-pod.sh`, `debug-pod.yaml` | Deploy or delete the `host-debug` pod on a node |
| `collect.sh` | Measures the node, the processes, the pod and the container, and prints them as one JSON object |
| `<page>.json` | For each test that can be checked on the host, an expression over `collect.sh`'s values, its tolerance and notes |

## The debug pod

```bash
KUBECONFIG=~/.kube/eks-voters.yaml host/debug-pod.sh ip-10-0-5-11.eu-west-1.compute.internal   # deploy it on the node
KUBECONFIG=~/.kube/eks-voters.yaml host/debug-pod.sh --delete                                  # delete it
```

It uses the voters debug image, `paulcarltondae/debug-pod:0.2.0`, which has bash, kubectl, jq, curl and python3, set `DEBUG_IMAGE` or `--image` to use another. The pod is replaced if it's on another node.

It's privileged, so only deploy it while testing:

- It runs as root, privileged, with the host's PID and network namespaces, so it sees every process and network interface on the node.
- The host's root filesystem is mounted read only at `/host`.
- Its service account can get and list nodes, pods, namespaces and persistent volumes, and read the kubelet's stats and metrics, `nodes/proxy`, `nodes/stats` and `nodes/metrics`, through the `host-debug` ClusterRole.
- It's in its own `host-debug` namespace, labelled `pod-security.kubernetes.io/enforce: privileged`, so it doesn't change the Pod Security level of an application's namespace. There are no Kyverno or ValidatingAdmissionPolicy policies on the voters cluster that block it.

## What's measured

`collect.sh` measures rates over `SAMPLE_SECONDS`, default 30, and reads:

- `/proc/stat`, `/proc/loadavg`, `/proc/meminfo`, `/proc/diskstats` and `/proc/net/dev`, the node's CPU states, load, memory, disks and network interfaces, as hostmetrics does
- `statvfs` of the mount point under `/host`, the filesystem's size, used and available bytes
- `/proc/<pid>/stat`, `status`, `io` and `fd` of the processes, the busiest by CPU, disk reads, disk writes, file descriptors and threads, as the tests choose them
- the kubelet's `/stats/summary` and `/metrics/cadvisor`, the node's, pod's and container's CPU, memory and filesystem
- the pod, node and the node's pods from the API: readiness, restarts, requests and limits, conditions and allocatable resources

The values are compared with the VictoriaMetrics value of the test, or the New Relic value with `--backend newrelic`. A 30 second sample can't validate a 10 minute average of a value that changes, so these tests have wide tolerances. Counters are validated exactly instead: a mapping with `vm_counter` compares the host's counter, e.g. an interface's received bytes, with VictoriaMetrics' raw counter at the same time, extrapolated from its last sample. These need VictoriaMetrics, `--backend compare` or `victoria-metrics`.

## What they show

- hostmetrics' `used` memory is `MemTotal - MemAvailable`. otel-node sends New Relic the free, buffered, cached and slab_reclaimable states as `free`, which overlaps `used`, so New Relic's used plus free is about 5% more than the node's memory, `memory_bytes_total` fails.
- `process.cpu.utilization` is the process' CPU time over the elapsed time divided by the number of CPUs.
- `process.disk.io` is `/proc/<pid>/io`'s `rchar` and `wchar`, the bytes read and written by system calls, not `read_bytes` and `write_bytes`, the bytes read from and written to storage. `process.disk.operations` is `syscr` and `syscw`.
- kubeletstats' `container.filesystem.usage`, used by the container pages, is the container's writable layer, 0 for most containers. otel-node sends the pod's `container.filesystem.usage` to New Relic as the pod filesystem's capacity minus available, the node's root filesystem usage.
