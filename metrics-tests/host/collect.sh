#!/usr/bin/env bash

# Measure a node, its processes and a pod on it, run in the host-debug pod, see debug-pod.sh, by run-tests.py
# --validate-host: kubectl exec -i -n host-debug host-debug -- bash -s -- <args> < collect.sh
# Usage: collect.sh <pod> <container> <namespace> <network interface> <mount point> <disk device> <pid>...
# Prints one JSON object of values, the keys are used by host/<page>.json. Rates are measured over SAMPLE_SECONDS,
# default 30. The host's /proc is the pod's, as it has the host's PID namespace, and the host's root is at /host

set -euo pipefail

export POD="${1:?usage: collect.sh <pod> <container> <namespace> <net_if> <mount_point> <disk_device> <pid>...}"
export CONTAINER="${2:?}" NAMESPACE="${3:?}" NET_IF="${4:?}" MOUNT_POINT="${5:?}" DISK_DEVICE="${6-}"
shift 6
export PIDS="$*"
export SAMPLE_SECONDS="${SAMPLE_SECONDS:-30}"

TOKEN="$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)"
KUBELET="https://${NODE_IP}:10250"
export STATS_FILE=/tmp/stats-summary.json CADVISOR_FILE=/tmp/cadvisor.txt POD_FILE=/tmp/pod.json NODE_FILE=/tmp/node.json PODS_FILE=/tmp/pods.json
curl -sfk -H "Authorization: Bearer ${TOKEN}" "${KUBELET}/stats/summary" > "${STATS_FILE}"
curl -sfk -H "Authorization: Bearer ${TOKEN}" "${KUBELET}/metrics/cadvisor" | grep "pod=\"${POD}\"" > "${CADVISOR_FILE}" || true
kubectl get pod -n "${NAMESPACE}" "${POD}" -o json > "${POD_FILE}"
kubectl get node "${NODE_NAME}" -o json > "${NODE_FILE}"
kubectl get pods -A --field-selector "spec.nodeName=${NODE_NAME}" -o json > "${PODS_FILE}"

python3 - <<'PY'
import json, os, re, time

PROC = '/proc'
pids = [p for p in os.environ['PIDS'].split() if p and p != '0']
net_if, mount_point = os.environ['NET_IF'], os.environ['MOUNT_POINT']
sample = float(os.environ['SAMPLE_SECONDS'])
ticks = os.sysconf('SC_CLK_TCK')
facts = {}


def read(path):
    with open(path) as f:
        return f.read()


def cpu_times():
    fields = read(f'{PROC}/stat').split('\n')[0].split()[1:]
    names = ['user', 'nice', 'system', 'idle', 'iowait', 'irq', 'softirq', 'steal']
    return dict(zip(names, map(int, fields[:8])))


def diskstats():
    disk_device = os.environ.get('DISK_DEVICE', '')
    disk_re = re.compile(disk_device) if disk_device else None
    out = {}
    for line in read(f'{PROC}/diskstats').splitlines():
        f = line.split()
        if f[2].startswith(('loop', 'ram')):
            continue
        if disk_re and not disk_re.search(f[2]):
            continue
        # reads completed, sectors read, writes completed, sectors written, ms doing I/O
        out[f[2]] = {'read_ops': int(f[3]), 'read_bytes': int(f[5]) * 512, 'write_ops': int(f[7]),
                     'write_bytes': int(f[9]) * 512, 'io_ms': int(f[12])}
    return out


def netdev():
    out = {}
    for line in read(f'{PROC}/net/dev').splitlines()[2:]:
        name, data = line.split(':', 1)
        f = list(map(int, data.split()))
        out[name.strip()] = {'rx_bytes': f[0], 'rx_packets': f[1], 'rx_errors': f[2], 'rx_dropped': f[3],
                             'tx_bytes': f[8], 'tx_packets': f[9], 'tx_errors': f[10], 'tx_dropped': f[11]}
    return out


def proc_stat(pid):
    """utime, stime in ticks, and the other values of a process."""
    stat = read(f'{PROC}/{pid}/stat')
    f = stat[stat.rindex(')') + 2:].split()
    status = dict(line.split(':', 1) for line in read(f'{PROC}/{pid}/status').splitlines() if ':' in line)
    io = dict(line.split(': ') for line in read(f'{PROC}/{pid}/io').splitlines())
    return {'utime': int(f[11]), 'stime': int(f[12]), 'threads': int(f[17]),
            'rss_bytes': int(status['VmRSS'].split()[0]) * 1024, 'vms_bytes': int(status['VmSize'].split()[0]) * 1024,
            'fds': len(os.listdir(f'{PROC}/{pid}/fd')), 'name': status['Name'].strip(),
            'read_bytes': int(io['read_bytes']), 'write_bytes': int(io['write_bytes']),
            'rchar': int(io['rchar']), 'wchar': int(io['wchar']), 'syscr': int(io['syscr']), 'syscw': int(io['syscw'])}


# Counters at the start and end of the sample
t0, cpu0, disk0, net0 = time.time(), cpu_times(), diskstats(), netdev()
procs0 = {pid: proc_stat(pid) for pid in pids if os.path.exists(f'{PROC}/{pid}')}
time.sleep(sample)
t1, cpu1, disk1, net1 = time.time(), cpu_times(), diskstats(), netdev()
procs1 = {pid: proc_stat(pid) for pid in procs0 if os.path.exists(f'{PROC}/{pid}')}
elapsed = t1 - t0

# CPU, the share of all the CPUs' time in each state, as hostmetrics' system.cpu.utilization
d = {k: cpu1[k] - cpu0[k] for k in cpu1}
total = sum(d.values()) or 1
for state, keys in (('user', ['user', 'nice']), ('system', ['system']), ('idle', ['idle']), ('wait', ['iowait']),
                    ('steal', ['steal']), ('interrupt', ['irq']), ('softirq', ['softirq'])):
    facts[f'cpu.{state}_percent'] = sum(d[k] for k in keys) / total * 100
facts['cpu.utilization_percent'] = 100 - facts['cpu.idle_percent']
ncpu = len([l for l in read(f'{PROC}/stat').splitlines() if re.match(r'cpu\d', l)])
facts['cpu.count'] = ncpu
load = read(f'{PROC}/loadavg').split()
facts.update({'load.1m': float(load[0]), 'load.5m': float(load[1]), 'load.15m': float(load[2])})
facts['processes.count'] = len([p for p in os.listdir(PROC) if p.isdigit()])

# Memory, the states as hostmetrics' system.memory.usage
mem = {k: int(v.split()[0]) * 1024 for k, v in (l.split(':') for l in read(f'{PROC}/meminfo').splitlines())}
used = mem['MemTotal'] - mem['MemAvailable']  # hostmetrics' used, gopsutil's Total - Available
facts.update({'memory.total_bytes': mem['MemTotal'], 'memory.free_bytes': mem['MemFree'], 'memory.used_bytes': used,
              'memory.available_bytes': mem['MemAvailable'], 'memory.buffered_bytes': mem['Buffers'],
              'memory.cached_bytes': mem['Cached'], 'memory.slab_reclaimable_bytes': mem['SReclaimable'],
              'memory.slab_unreclaimable_bytes': mem['SUnreclaim'],
              'memory.not_used_bytes': mem['MemTotal'] - used,
              # otel-node sends New Relic the free, buffered, cached and slab_reclaimable states as free
              'memory.nr_free_bytes': mem['MemFree'] + mem['Buffers'] + mem['Cached'] + mem['SReclaimable'],
              'memory.used_percent': used / mem['MemTotal'] * 100,
              'swap.total_bytes': mem['SwapTotal'], 'swap.free_bytes': mem['SwapFree'],
              'swap.used_bytes': mem['SwapTotal'] - mem['SwapFree']})

# The mount point's filesystem, as hostmetrics' system.filesystem.*: utilization is used / (used + available)
st = os.statvfs('/host' + (mount_point if mount_point != '/' else ''))
fs_used, fs_avail, fs_reserved = (st.f_blocks - st.f_bfree) * st.f_frsize, st.f_bavail * st.f_frsize, (st.f_bfree - st.f_bavail) * st.f_frsize
facts.update({'fs.total_bytes': st.f_blocks * st.f_frsize, 'fs.used_bytes': fs_used, 'fs.free_bytes': fs_avail,
              'fs.reserved_bytes': fs_reserved, 'fs.utilization_percent': fs_used / (fs_used + fs_avail) * 100})

# Disks, the devices matching --disk-device (or all when empty), as hostmetrics sums the configured devices
for key in ('read_ops', 'write_ops', 'read_bytes', 'write_bytes'):
    facts[f'disk.{key}_per_s'] = sum(disk1[n][key] - disk0[n][key] for n in disk1 if n in disk0) / elapsed
    facts[f'disk.{key}_total'] = sum(disk1[n][key] for n in disk1)
facts['disk.devices'] = len(disk1)
facts['disk.busy_percent_avg'] = sum((disk1[n]['io_ms'] - disk0[n]['io_ms']) / 1000 / elapsed for n in disk1 if n in disk0) / len(disk1) * 100
for n in disk1:
    facts[f'disk.{n}.busy_percent'] = (disk1[n]['io_ms'] - disk0[n]['io_ms']) / 1000 / elapsed * 100

# Network, the interface and all but lo
for key in net1.get(net_if, {}):
    facts[f'net.if.{key}_per_s'] = (net1[net_if][key] - net0[net_if][key]) / elapsed
    facts[f'net.all.{key}_per_s'] = sum(net1[n][key] - net0[n][key] for n in net1 if n != 'lo' and n in net0) / elapsed
    facts[f'net.if.{key}_total'] = net1[net_if][key]
    facts[f'net.all.{key}_total'] = sum(net1[n][key] for n in net1 if n != 'lo')
facts['net.devices'] = len([n for n in net1 if n != 'lo'])

# Processes, process.cpu.utilization is the process' CPU time / elapsed / the number of CPUs
for pid, p1 in procs1.items():
    p0 = procs0[pid]
    k = f'process.{pid}.'
    user, system = (p1['utime'] - p0['utime']) / ticks / elapsed, (p1['stime'] - p0['stime']) / ticks / elapsed
    facts.update({k + 'cpu_user_percent': user / ncpu * 100, k + 'cpu_system_percent': system / ncpu * 100,
                  k + 'cpu_percent': (user + system) / ncpu * 100, k + 'rss_bytes': p1['rss_bytes'],
                  k + 'vms_bytes': p1['vms_bytes'], k + 'threads': p1['threads'], k + 'fds': p1['fds']})
    for io in ('read_bytes', 'write_bytes', 'rchar', 'wchar', 'syscr', 'syscw'):
        facts[k + io + '_total'] = p1[io]
        facts[k + io + '_per_s'] = (p1[io] - p0[io]) / elapsed
for i, pid in enumerate(pids):
    # pid0 to pid4, the order run-tests.py passes them: CPU, disk read, disk write, file descriptors, threads
    for key in [k for k in list(facts) if k.startswith(f'process.{pid}.')]:
        facts[f'process.pid{i}.' + key.split('.', 2)[2]] = facts[key]

# The kubelet's stats summary, the node's and the pod's
stats = json.load(open(os.environ['STATS_FILE']))
node = stats['node']
facts.update({'kubelet.node.cpu_cores': node['cpu']['usageNanoCores'] / 1e9,
              'kubelet.node.memory_working_set_bytes': node['memory']['workingSetBytes'],
              'kubelet.node.fs_used_bytes': node['fs']['usedBytes'], 'kubelet.node.fs_capacity_bytes': node['fs']['capacityBytes'],
              'kubelet.node.runtime_fs_used_bytes': node.get('runtime', {}).get('imageFs', {}).get('usedBytes', 0),
              'kubelet.node.runtime_fs_capacity_bytes': node.get('runtime', {}).get('imageFs', {}).get('capacityBytes', 0)})
facts['kubelet.node.cpu_percent'] = facts['kubelet.node.cpu_cores'] / ncpu * 100
# otel-node's node.cpu.usage.percentage and node.memory.usage.percentage: the sum of the containers' usage over
# the node's allocatable CPU and memory
facts['kubelet.containers.cpu_cores_sum'] = sum(c.get('cpu', {}).get('usageNanoCores', 0) for p in stats['pods'] for c in p['containers']) / 1e9
facts['kubelet.containers.memory_usage_bytes_sum'] = sum(c.get('memory', {}).get('usageBytes', 0) for p in stats['pods'] for c in p['containers'])
for pod in stats['pods']:
    if pod['podRef']['name'] != os.environ['POD'] or pod['podRef']['namespace'] != os.environ['NAMESPACE']:
        continue
    facts['kubelet.pod.cpu_cores'] = pod['cpu']['usageNanoCores'] / 1e9
    facts['kubelet.pod.memory_working_set_bytes'] = pod['memory']['workingSetBytes']
    facts['kubelet.pod.network_rx_bytes_total'] = pod.get('network', {}).get('rxBytes', 0)
    facts['kubelet.pod.network_tx_bytes_total'] = pod.get('network', {}).get('txBytes', 0)
    for c in pod['containers']:
        if c['name'] == os.environ['CONTAINER']:
            facts.update({'kubelet.container.cpu_cores': c['cpu']['usageNanoCores'] / 1e9,
                          'kubelet.container.cpu_seconds_total': c['cpu']['usageCoreNanoSeconds'] / 1e9,
                          'kubelet.container.memory_working_set_bytes': c['memory']['workingSetBytes'],
                          'kubelet.container.memory_rss_bytes': c['memory'].get('rssBytes', 0),
                          'kubelet.container.rootfs_used_bytes': c.get('rootfs', {}).get('usedBytes', 0),
                          'kubelet.container.rootfs_capacity_bytes': c.get('rootfs', {}).get('capacityBytes', 0),
                          'kubelet.container.rootfs_available_bytes': c.get('rootfs', {}).get('availableBytes', 0)})

# cAdvisor's values for the container
for line in open(os.environ['CADVISOR_FILE']):
    m = re.match(r'(\w+)\{(.*)\} ([0-9.e+-]+)', line)
    if not m:
        continue
    name, labels, value = m.groups()
    if f'container="{os.environ["CONTAINER"]}"' in labels:
        if name in ('container_memory_mapped_file', 'container_memory_working_set_bytes', 'container_spec_memory_limit_bytes',
                    'container_cpu_usage_seconds_total'):
            facts[f'cadvisor.container.{name}'] = float(value)
    elif 'container=""' in labels or 'container="POD"' in labels or 'interface=' in labels:
        if name.startswith('container_network_') and name.endswith('_total'):
            facts[f'cadvisor.pod.{name}'] = facts.get(f'cadvisor.pod.{name}', 0) + float(value)
            # The largest interface's, as NRQL's max() of the pod's series
            facts[f'cadvisor.pod.max_{name}'] = max(facts.get(f'cadvisor.pod.max_{name}', 0), float(value))

# The pod and container from the API
pod = json.load(open(os.environ['POD_FILE']))
for c in pod['spec']['containers']:
    if c['name'] == os.environ['CONTAINER']:
        res = c.get('resources', {})

        def quantity(v):
            units = {'m': 1e-3, 'Ki': 1024, 'Mi': 1024 ** 2, 'Gi': 1024 ** 3, 'k': 1e3, 'M': 1e6, 'G': 1e9}
            for u, f in units.items():
                if v.endswith(u):
                    return float(v[:-len(u)]) * f
            return float(v)
        for kind in ('requests', 'limits'):
            for r, v in res.get(kind, {}).items():
                facts[f'container.{kind}.{r}'] = quantity(v)
for s in pod['status'].get('containerStatuses', []):
    if s['name'] == os.environ['CONTAINER']:
        facts['container.restarts'] = s['restartCount']
        facts['container.ready'] = 1 if s['ready'] else 0
facts['pod.ready'] = 1 if any(c['type'] == 'Ready' and c['status'] == 'True' for c in pod['status']['conditions']) else 0
facts['pod.scheduled'] = 1 if any(c['type'] == 'PodScheduled' and c['status'] == 'True' for c in pod['status']['conditions']) else 0
facts['pod.restarts'] = sum(s['restartCount'] for s in pod['status'].get('containerStatuses', []))
facts['pod.containers'] = len(pod['spec']['containers'])

# The node from the API
nodeobj = json.load(open(os.environ['NODE_FILE']))
for c in nodeobj['status']['conditions']:
    facts[f'node.condition.{c["type"]}'] = 1 if c['status'] == 'True' else 0
facts['node.allocatable.pods'] = float(nodeobj['status']['allocatable']['pods'])
facts['node.allocatable.cpu'] = float(nodeobj['status']['allocatable']['cpu'].rstrip('m')) / (1000 if nodeobj['status']['allocatable']['cpu'].endswith('m') else 1)
mem_alloc = nodeobj['status']['allocatable']['memory']
facts['node.allocatable.memory'] = float(mem_alloc[:-2]) * {'Ki': 1024, 'Mi': 1024 ** 2, 'Gi': 1024 ** 3}[mem_alloc[-2:]] if mem_alloc[-2:] in ('Ki', 'Mi', 'Gi') else float(mem_alloc)
facts['node.cpu_usage_percent'] = facts['kubelet.containers.cpu_cores_sum'] / facts['node.allocatable.cpu'] * 100
facts['node.memory_usage_percent'] = facts['kubelet.containers.memory_usage_bytes_sum'] / facts['node.allocatable.memory'] * 100
pods = json.load(open(os.environ['PODS_FILE']))['items']
facts['node.pods_running'] = len([p for p in pods if p['status'].get('phase') == 'Running'])
facts['node.pod_capacity_percent'] = facts['node.pods_running'] / facts['node.allocatable.pods'] * 100

facts['time'] = t1  # when the counters were read, for comparing them with VictoriaMetrics' counters
print(json.dumps(facts, sort_keys=True))
PY
