"""Panels of the New Relic comparison dashboards, see README.md.

Each panel has the NRQL New Relic uses, or would use, for the chart and the equivalent MetricsQL, so the Grafana panel
and the New Relic chart show the same numbers for the same cluster, host and time range. build.py generates the
dashboards from them and compare.py runs both queries and compares the results.

NRQL placeholders: {cluster}, {host}. MetricsQL uses the dashboard variables $cluster, $host and $namespace, and
Grafana's $__interval (timeseries), $__range (stat and table) and $__rate_interval.

Panel keys:
  title, type: stat, timeseries or table
  unit: Grafana unit, e.g. percent, bytes, Bps, short, cores (shown as short)
  nrql: the New Relic query
  targets: list of (legend, MetricsQL), the legend matches the NRQL alias when the NRQL has several aliases
  facets: list of (NRQL attribute, MetricsQL label) pairs the NRQL facets by, compare.py matches results using them
  note: optional, added to the panel description, e.g. how the panel differs from New Relic
  w, h: optional width and height, stat 4x4, timeseries 12x8, table 24x8 by default
"""

C = 'k8s.cluster.name = \'{cluster}\''
H = 'host.name = \'{host}\''

# Pod phase values of k8s.pod.phase, from the k8s_cluster receiver
PHASES = [('Pending', 1), ('Running', 2), ('Succeeded', 3), ('Failed', 4), ('Unknown', 5)]

NODE_UNAVAILABLE_NRQL = (
    "filter(uniqueCount(k8s.cluster.name, k8s.node.name), WHERE (condition = 'Ready' AND status = 'false') OR "
    "(condition IN ('MemoryPressure', 'DiskPressure', 'PIDPressure', 'NetworkUnavailable') AND status = 'true') OR "
    "status = 'unknown')")
# kube_node_status_condition has a series for each status, set to 1 for the node's current status. otel-cluster only
# sends the series set to 1 to New Relic, filter/exclude_zero_value_kube_node_status_condition, so == 1 here
NODE_UNAVAILABLE_SELECTOR = (
    '(kube_node_status_condition{{cluster="$cluster",condition="Ready",status="false"}}'
    ' or kube_node_status_condition{{cluster="$cluster",condition=~"MemoryPressure|DiskPressure|PIDPressure|NetworkUnavailable",status="true"}}'
    ' or kube_node_status_condition{{cluster="$cluster",status="unknown"}}) == 1')


def top_avg(k, expr):
    """The k series of expr with the highest average over the dashboard's time range, MetricsQL's topk_avg in PromQL,
    so the panel works with Mimir as well as VictoriaMetrics."""
    return f'{expr} and topk({k}, avg_over_time(({expr})[$__range:$__interval] @ end()))'


def pods_in_phase(window, by=''):
    """MetricsQL counting the pods in each phase, the latest k8s.pod.phase in the window."""
    group = f' by ({by})' if by else ''
    return [(name, f'count{group}(last_over_time(k8s_pod_phase{{cluster="$cluster",k8s_namespace_name=~"$namespace"}}[{window}]) == {value})')
            for name, value in PHASES]


def pods_in_phase_nrql(facet=''):
    selects = ', '.join(f"filter(uniqueCount(k8s.pod.uid), WHERE k8s.pod.phase = {value}) AS '{name}'" for name, value in PHASES)
    return f"SELECT {selects} FROM Metric WHERE metricName = 'k8s.pod.phase' AND {C}{facet}"


CLUSTER = {
    'file': 'nr-k8s-cluster-overview',
    'uid': 'nr-k8s-cluster-overview',
    'title': 'New Relic / Kubernetes Cluster Overview',
    'description': 'The New Relic Kubernetes cluster explorer overview and the Kubernetes cluster entity\'s golden '
                   'metrics, each panel\'s description has the NRQL it matches',
    'variables': ['cluster', 'namespace'],
    'rows': [
        ('Golden metrics, as on the New Relic cluster entity', [
            {'title': 'CPU usage (%)', 'type': 'stat', 'unit': 'percent',
             'nrql': f"SELECT average(node.cpu.usage.percentage) * 100 AS 'Cpu Usage' FROM Metric WHERE {C}",
             'targets': [('Cpu Usage', 'avg(avg_over_time(node_cpu_usage_percentage{cluster="$cluster"}[$__range])) * 100')]},
            {'title': 'Memory usage (%)', 'type': 'stat', 'unit': 'percent',
             'nrql': f"SELECT average(node.memory.usage.percentage) * 100 AS 'Memory Usage' FROM Metric WHERE {C}",
             'targets': [('Memory Usage', 'avg(avg_over_time(node_memory_usage_percentage{cluster="$cluster"}[$__range])) * 100')]},
            {'title': 'Nodes unavailable', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT {NODE_UNAVAILABLE_NRQL} AS 'Nodes Unavailable' FROM Metric WHERE {C} AND metricName = 'kube_node_status_condition' AND k8s.node.name IS NOT NULL",
             'targets': [('Nodes Unavailable', 'count(count by (k8s_node_name) (max_over_time((' + NODE_UNAVAILABLE_SELECTOR.format() + ')[$__range:]))) or vector(0)')]},
            {'title': 'Nodes', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT uniqueCount(k8s.node.name) AS 'Nodes' FROM Metric WHERE {C} AND metricName = 'k8s.node.cpu.usage'",
             'targets': [('Nodes', 'count(count by (k8s_node_name) (last_over_time(k8s_node_cpu_usage{cluster="$cluster"}[$__range])))')]},
            {'title': 'Namespaces', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT uniqueCount(k8s.namespace.name) AS 'Namespaces' FROM Metric WHERE {C} AND metricName = 'k8s.pod.phase'",
             'targets': [('Namespaces', 'count(count by (k8s_namespace_name) (last_over_time(k8s_pod_phase{cluster="$cluster"}[$__range])))')]},
            {'title': 'Deployments', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT uniqueCount(k8s.namespace.name, k8s.deployment.name) AS 'Deployments' FROM Metric WHERE {C} AND metricName = 'k8s.deployment.desired'",
             'targets': [('Deployments', 'count(count by (k8s_namespace_name, k8s_deployment_name) (last_over_time(k8s_deployment_desired{cluster="$cluster"}[$__range])))')]},
            {'title': 'Pods running', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT uniqueCount(k8s.pod.uid) AS 'Running' FROM Metric WHERE {C} AND metricName = 'k8s.pod.phase' AND k8s.pod.phase = 2",
             'targets': [('Running', 'count(last_over_time(k8s_pod_phase{cluster="$cluster"}[$__range]) == 2) or vector(0)')]},
            {'title': 'Pods pending', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT uniqueCount(k8s.pod.uid) AS 'Pending' FROM Metric WHERE {C} AND metricName = 'k8s.pod.phase' AND k8s.pod.phase = 1",
             'targets': [('Pending', 'count(last_over_time(k8s_pod_phase{cluster="$cluster"}[$__range]) == 1) or vector(0)')]},
            {'title': 'Pods failed', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT uniqueCount(k8s.pod.uid) AS 'Failed' FROM Metric WHERE {C} AND metricName = 'k8s.pod.phase' AND k8s.pod.phase = 4",
             'targets': [('Failed', 'count(last_over_time(k8s_pod_phase{cluster="$cluster"}[$__range]) == 4) or vector(0)')]},
            {'title': 'Containers', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT uniqueCount(k8s.pod.uid, k8s.container.name) AS 'Containers' FROM Metric WHERE {C} AND metricName = 'k8s.container.ready'",
             'targets': [('Containers', 'count(count by (k8s_pod_uid, k8s_container_name) (last_over_time(k8s_container_ready{cluster="$cluster"}[$__range])))')]},
            {'title': 'CPU cores used', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT average(k8s.node.cpu.usage) * uniqueCount(k8s.node.name) AS 'Cores used' FROM Metric WHERE {C} AND metricName = 'k8s.node.cpu.usage'",
             'targets': [('Cores used', 'sum(avg_over_time(k8s_node_cpu_usage{cluster="$cluster"}[$__range]))')],
             'note': 'The sum of the nodes\' average CPU usage, in NRQL the average of all the nodes\' datapoints times the number of nodes'},
            {'title': 'Memory used (working set)', 'type': 'stat', 'unit': 'bytes',
             'nrql': f"SELECT average(k8s.node.memory.working_set) * uniqueCount(k8s.node.name) AS 'Memory used' FROM Metric WHERE {C} AND metricName = 'k8s.node.memory.working_set'",
             'targets': [('Memory used', 'sum(avg_over_time(k8s_node_memory_working_set_bytes{cluster="$cluster"}[$__range]))')]},
        ]),
        ('Nodes', [
            {'title': 'CPU usage (%) by node', 'type': 'timeseries', 'unit': 'percent',
             'nrql': f"SELECT average(node.cpu.usage.percentage) * 100 FROM Metric WHERE {C} FACET k8s.node.name TIMESERIES",
             'targets': [('{{k8s_node_name}}', 'avg by (k8s_node_name) (avg_over_time(node_cpu_usage_percentage{cluster="$cluster"}[$__interval])) * 100')],
             'facets': [('k8s.node.name', 'k8s_node_name')]},
            {'title': 'Memory usage (%) by node', 'type': 'timeseries', 'unit': 'percent',
             'nrql': f"SELECT average(node.memory.usage.percentage) * 100 FROM Metric WHERE {C} FACET k8s.node.name TIMESERIES",
             'targets': [('{{k8s_node_name}}', 'avg by (k8s_node_name) (avg_over_time(node_memory_usage_percentage{cluster="$cluster"}[$__interval])) * 100')],
             'facets': [('k8s.node.name', 'k8s_node_name')]},
            {'title': 'CPU cores, used and allocatable', 'type': 'timeseries', 'unit': 'short',
             'nrql': f"SELECT filter(average(k8s.node.cpu.usage) * uniqueCount(k8s.node.name), WHERE metricName = 'k8s.node.cpu.usage') AS 'Used', "
                     f"filter(average(kube_node_status_allocatable) * uniqueCount(k8s.node.name), WHERE metricName = 'kube_node_status_allocatable' AND resource = 'cpu') AS 'Allocatable' "
                     f"FROM Metric WHERE {C} TIMESERIES",
             'targets': [('Used', 'sum(avg_over_time(k8s_node_cpu_usage{cluster="$cluster"}[$__interval]))'),
                         ('Allocatable', 'sum(avg_over_time(kube_node_status_allocatable{cluster="$cluster",resource="cpu"}[$__interval]))')]},
            {'title': 'Memory, used (working set) and allocatable', 'type': 'timeseries', 'unit': 'bytes',
             'nrql': f"SELECT filter(average(k8s.node.memory.working_set) * uniqueCount(k8s.node.name), WHERE metricName = 'k8s.node.memory.working_set') AS 'Used', "
                     f"filter(average(kube_node_status_allocatable) * uniqueCount(k8s.node.name), WHERE metricName = 'kube_node_status_allocatable' AND resource = 'memory') AS 'Allocatable' "
                     f"FROM Metric WHERE {C} TIMESERIES",
             'targets': [('Used', 'sum(avg_over_time(k8s_node_memory_working_set_bytes{cluster="$cluster"}[$__interval]))'),
                         ('Allocatable', 'sum(avg_over_time(kube_node_status_allocatable{cluster="$cluster",resource="memory"}[$__interval]))')]},
            {'title': 'Node filesystem usage (%)', 'type': 'timeseries', 'unit': 'percent',
             'nrql': f"SELECT average(k8s.node.filesystem.usage) / average(k8s.node.filesystem.capacity) * 100 FROM Metric WHERE {C} FACET k8s.node.name TIMESERIES",
             'targets': [('{{k8s_node_name}}', 'avg by (k8s_node_name) (avg_over_time(k8s_node_filesystem_usage_bytes{cluster="$cluster"}[$__interval])) / avg by (k8s_node_name) (avg_over_time(k8s_node_filesystem_capacity_bytes{cluster="$cluster"}[$__interval])) * 100')],
             'facets': [('k8s.node.name', 'k8s_node_name')]},
            {'title': 'Network traffic received by node (bytes/s)', 'type': 'timeseries', 'unit': 'Bps',
             'nrql': f"SELECT rate(sum(system.network.io), 1 second) FROM Metric WHERE {C} AND device != 'lo' AND direction = 'receive' FACET host.name TIMESERIES",
             'targets': [('{{k8s_node_name}}', 'sum by (k8s_node_name) (rate(system_network_io_bytes_total{cluster="$cluster",device!="lo",direction="receive"}[$__rate_interval]))')],
             'facets': [('host.name', 'k8s_node_name')]},
            {'title': 'Network traffic transmitted by node (bytes/s)', 'type': 'timeseries', 'unit': 'Bps',
             'nrql': f"SELECT rate(sum(system.network.io), 1 second) FROM Metric WHERE {C} AND device != 'lo' AND direction = 'transmit' FACET host.name TIMESERIES",
             'targets': [('{{k8s_node_name}}', 'sum by (k8s_node_name) (rate(system_network_io_bytes_total{cluster="$cluster",device!="lo",direction="transmit"}[$__rate_interval]))')],
             'facets': [('host.name', 'k8s_node_name')]},
            {'title': 'Nodes unavailable', 'type': 'timeseries', 'unit': 'short',
             'nrql': f"SELECT {NODE_UNAVAILABLE_NRQL} AS 'Nodes Unavailable' FROM Metric WHERE {C} AND metricName = 'kube_node_status_condition' AND k8s.node.name IS NOT NULL TIMESERIES",
             'targets': [('Nodes Unavailable', 'count(count by (k8s_node_name) (max_over_time((' + NODE_UNAVAILABLE_SELECTOR.format() + ')[$__interval:]))) or vector(0)')]},
            {'title': 'Nodes', 'type': 'table', 'unit': 'short',
             'nrql': f"SELECT average(node.cpu.usage.percentage) * 100 AS 'CPU %', average(node.memory.usage.percentage) * 100 AS 'Memory %', "
                     f"average(k8s.node.cpu.usage) AS 'CPU cores', average(k8s.node.memory.working_set) AS 'Memory working set', "
                     f"filter(uniqueCount(k8s.pod.uid), WHERE metricName = 'k8s.pod.phase' AND k8s.pod.phase = 2) AS 'Running pods' "
                     f"FROM Metric WHERE {C} FACET k8s.node.name",
             'targets': [('CPU %', 'avg by (k8s_node_name) (avg_over_time(node_cpu_usage_percentage{cluster="$cluster"}[$__range])) * 100'),
                         ('Memory %', 'avg by (k8s_node_name) (avg_over_time(node_memory_usage_percentage{cluster="$cluster"}[$__range])) * 100'),
                         ('CPU cores', 'avg by (k8s_node_name) (avg_over_time(k8s_node_cpu_usage{cluster="$cluster"}[$__range]))'),
                         ('Memory working set', 'avg by (k8s_node_name) (avg_over_time(k8s_node_memory_working_set_bytes{cluster="$cluster"}[$__range]))'),
                         ('Running pods', 'count by (k8s_node_name) (last_over_time(k8s_pod_phase{cluster="$cluster"}[$__range]) == 2)')],
             'facets': [('k8s.node.name', 'k8s_node_name')],
             'units': {'Memory working set': 'bytes', 'CPU %': 'percent', 'Memory %': 'percent'}},
        ]),
        ('Pods and namespaces', [
            {'title': 'Pods by phase', 'type': 'timeseries', 'unit': 'short',
             'nrql': pods_in_phase_nrql() + ' TIMESERIES',
             'targets': pods_in_phase('$__interval'),
             'note': 'Pods whose latest phase in the interval is the phase, New Relic counts the pods with a datapoint in the phase'},
            {'title': 'CPU cores used by namespace', 'type': 'timeseries', 'unit': 'short', 'stack': True,
             'nrql': f"SELECT average(k8s.pod.cpu.usage) * uniqueCount(k8s.pod.uid) FROM Metric WHERE {C} AND metricName = 'k8s.pod.cpu.usage' FACET k8s.namespace.name TIMESERIES",
             'targets': [('{{k8s_namespace_name}}', 'sum by (k8s_namespace_name) (avg_over_time(k8s_pod_cpu_usage{cluster="$cluster",k8s_namespace_name=~"$namespace"}[$__interval]))')],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name')]},
            {'title': 'Memory working set by namespace', 'type': 'timeseries', 'unit': 'bytes', 'stack': True,
             'nrql': f"SELECT average(k8s.pod.memory.working_set) * uniqueCount(k8s.pod.uid) FROM Metric WHERE {C} AND metricName = 'k8s.pod.memory.working_set' FACET k8s.namespace.name TIMESERIES",
             'targets': [('{{k8s_namespace_name}}', 'sum by (k8s_namespace_name) (avg_over_time(k8s_pod_memory_working_set_bytes{cluster="$cluster",k8s_namespace_name=~"$namespace"}[$__interval]))')],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name')]},
            {'title': 'Pods by namespace and phase', 'type': 'table', 'unit': 'short',
             'nrql': pods_in_phase_nrql(' FACET k8s.namespace.name'),
             'targets': pods_in_phase('$__range', 'k8s_namespace_name'),
             'facets': [('k8s.namespace.name', 'k8s_namespace_name')]},
        ]),
    ],
}

GOLDEN_NETWORK_NOTE = (
    'The average traffic per network device, as the New Relic golden metric\'s NRQL, not the host\'s total, see the '
    'Network row for the total. The golden metric New Relic shows, newrelic.goldenmetrics.infra.host.networkTraffic*, '
    'is lower, its NRQL has no metricName, so it divides by the intervals of the other network metrics too')

# otel-node's New Relic pipeline sets every system.memory.usage state but used to free and sums them, cached, buffered
# and slab_reclaimable are sent as 0, and drops the softirq CPU state, see filter/exclude_memory_usage,
# transform/make_all_free and filter/exclude_cpu_utilization
NR_MEMORY_NOTE = ('otel-node sends New Relic used and free, free is every other state, cached, buffered and slab, '
                  'which New Relic has as 0. VictoriaMetrics has each state, they are summed as free here')

HOST = {
    'file': 'nr-host-summary',
    'uid': 'nr-host-summary',
    'title': 'New Relic / Host Summary',
    'description': 'The New Relic infrastructure host summary of an OpenTelemetry host, i.e. a node\'s hostmetrics, '
                   'each panel\'s description has the NRQL it matches',
    'variables': ['cluster', 'host'],
    'rows': [
        ('Golden metrics, as on the New Relic host entity', [
            {'title': 'CPU usage (%)', 'type': 'stat', 'unit': 'percent',
             'nrql': f"SELECT average(1 - system.cpu.utilization) * 100 AS 'Cpu Usage' FROM Metric WHERE {H} AND state = 'idle'",
             'targets': [('Cpu Usage', '(1 - avg(avg_over_time(system_cpu_utilization_ratio{cluster="$cluster",k8s_node_name="$host",state="idle"}[$__range]))) * 100')],
             'note': 'newrelic.goldenmetrics.infra.host.cpuUsage, see the New Relic entity definition infra-host golden_metrics.yml'},
            {'title': 'Memory usage (%)', 'type': 'stat', 'unit': 'percent',
             'nrql': f"SELECT average(system.memory.utilization) * 100 AS 'Memory Usage' FROM Metric WHERE {H} AND state = 'used'",
             'targets': [('Memory Usage', 'avg(avg_over_time(system_memory_utilization_ratio{cluster="$cluster",k8s_node_name="$host",state="used"}[$__range])) * 100')]},
            {'title': 'Storage usage (%)', 'type': 'stat', 'unit': 'percent',
             'nrql': f"SELECT average(system.filesystem.utilization) * 100 AS 'Storage Usage' FROM Metric WHERE {H} AND type != 'squashfs'",
             'targets': [('Storage Usage', 'avg(avg_over_time(system_filesystem_utilization_ratio{cluster="$cluster",k8s_node_name="$host",type!="squashfs"}[$__range])) * 100')],
             'note': 'The average of the filesystems\' utilisation, not the total used over the total size'},
            {'title': 'Network receive traffic (bytes/s)', 'type': 'stat', 'unit': 'Bps',
             'nrql': f"SELECT sum(system.network.io) / sum((endTimestamp - timestamp) / 1000) AS 'Network Traffic Rx' FROM Metric WHERE {H} AND metricName = 'system.network.io' AND device != 'lo' AND direction = 'receive'",
             'targets': [('Network Traffic Rx', 'avg(rate(system_network_io_bytes_total{cluster="$cluster",k8s_node_name="$host",device!="lo",direction="receive"}[$__range]))')],
             'note': GOLDEN_NETWORK_NOTE},
            {'title': 'Network transmit traffic (bytes/s)', 'type': 'stat', 'unit': 'Bps',
             'nrql': f"SELECT sum(system.network.io) / sum((endTimestamp - timestamp) / 1000) AS 'Network Traffic Tx' FROM Metric WHERE {H} AND metricName = 'system.network.io' AND device != 'lo' AND direction = 'transmit'",
             'targets': [('Network Traffic Tx', 'avg(rate(system_network_io_bytes_total{cluster="$cluster",k8s_node_name="$host",device!="lo",direction="transmit"}[$__range]))')],
             'note': GOLDEN_NETWORK_NOTE},
            {'title': 'Load average (1m)', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT average(`system.cpu.load_average.1m`) AS 'Load average' FROM Metric WHERE {H}",
             'targets': [('Load average', 'avg(avg_over_time(system_cpu_load_average_1m{cluster="$cluster",k8s_node_name="$host"}[$__range]))')]},
            {'title': 'CPUs', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT latest(system.cpu.logical.count) AS 'CPUs' FROM Metric WHERE {H}",
             'targets': [('CPUs', 'max(last_over_time(system_cpu_logical_count{cluster="$cluster",k8s_node_name="$host"}[$__range]))')]},
            {'title': 'Memory total', 'type': 'stat', 'unit': 'bytes',
             'nrql': f"SELECT average(system.memory.usage) * uniqueCount(state) AS 'Memory total' FROM Metric WHERE {H} AND metricName = 'system.memory.usage'",
             'targets': [('Memory total', 'sum(avg_over_time(system_memory_usage_bytes{cluster="$cluster",k8s_node_name="$host"}[$__range]))')],
             'note': 'The sum of the memory states, used, free, buffered, cached, slab'},
            {'title': 'Processes', 'type': 'stat', 'unit': 'short',
             'nrql': f"SELECT average(system.processes.count) * uniqueCount(status) AS 'Processes' FROM Metric WHERE {H} AND metricName = 'system.processes.count'",
             'targets': [('Processes', 'sum(avg_over_time(system_processes_count{cluster="$cluster",k8s_node_name="$host"}[$__range]))')]},
        ]),
        ('CPU and memory', [
            {'title': 'CPU usage (%)', 'type': 'timeseries', 'unit': 'percent',
             'nrql': f"SELECT average(1 - system.cpu.utilization) * 100 AS 'Cpu Usage' FROM Metric WHERE {H} AND state = 'idle' TIMESERIES",
             'targets': [('Cpu Usage', '(1 - avg(avg_over_time(system_cpu_utilization_ratio{cluster="$cluster",k8s_node_name="$host",state="idle"}[$__interval]))) * 100')]},
            {'title': 'CPU by state (%)', 'type': 'timeseries', 'unit': 'percent', 'stack': True,
             'nrql': f"SELECT average(system.cpu.utilization) * 100 FROM Metric WHERE {H} AND state != 'idle' FACET state TIMESERIES",
             'targets': [('{{state}}', 'avg by (state) (avg_over_time(system_cpu_utilization_ratio{cluster="$cluster",k8s_node_name="$host",state!~"idle|softirq"}[$__interval])) * 100')],
             'facets': [('state', 'state')],
             'note': 'otel-node doesn\'t send the softirq state to New Relic, so it isn\'t shown'},
            {'title': 'Load average', 'type': 'timeseries', 'unit': 'short',
             'nrql': f"SELECT average(`system.cpu.load_average.1m`) AS '1 minute', average(`system.cpu.load_average.5m`) AS '5 minutes', average(`system.cpu.load_average.15m`) AS '15 minutes' FROM Metric WHERE {H} TIMESERIES",
             'targets': [('1 minute', 'avg(avg_over_time(system_cpu_load_average_1m{cluster="$cluster",k8s_node_name="$host"}[$__interval]))'),
                         ('5 minutes', 'avg(avg_over_time(system_cpu_load_average_5m{cluster="$cluster",k8s_node_name="$host"}[$__interval]))'),
                         ('15 minutes', 'avg(avg_over_time(system_cpu_load_average_15m{cluster="$cluster",k8s_node_name="$host"}[$__interval]))')]},
            {'title': 'Memory usage (%)', 'type': 'timeseries', 'unit': 'percent',
             'nrql': f"SELECT average(system.memory.utilization) * 100 AS 'Memory Usage' FROM Metric WHERE {H} AND state = 'used' TIMESERIES",
             'targets': [('Memory Usage', 'avg(avg_over_time(system_memory_utilization_ratio{cluster="$cluster",k8s_node_name="$host",state="used"}[$__interval])) * 100')]},
            {'title': 'Memory used and free', 'type': 'timeseries', 'unit': 'bytes', 'stack': True,
             'nrql': f"SELECT filter(average(system.memory.usage), WHERE state = 'used') AS 'used', filter(average(system.memory.usage), WHERE state = 'free') AS 'free' FROM Metric WHERE {H} TIMESERIES",
             'targets': [('used', 'sum(avg_over_time(system_memory_usage_bytes{cluster="$cluster",k8s_node_name="$host",state="used"}[$__interval]))'),
                         ('free', 'sum(avg_over_time(system_memory_usage_bytes{cluster="$cluster",k8s_node_name="$host",state!="used"}[$__interval]))')],
             'note': NR_MEMORY_NOTE},
            {'title': 'Paging operations (per second)', 'type': 'timeseries', 'unit': 'ops',
             'nrql': f"SELECT rate(sum(system.paging.operations), 1 second) FROM Metric WHERE {H} FACET direction TIMESERIES",
             'targets': [('{{direction}}', 'sum by (direction) (rate(system_paging_operations_total{cluster="$cluster",k8s_node_name="$host"}[$__rate_interval]))')],
             'facets': [('direction', 'direction')]},
        ]),
        ('Storage', [
            {'title': 'Storage usage (%) by mount point', 'type': 'timeseries', 'unit': 'percent',
             'nrql': f"SELECT average(system.filesystem.utilization) * 100 FROM Metric WHERE {H} AND type != 'squashfs' FACET mountpoint TIMESERIES",
             'targets': [('{{mountpoint}}', 'avg by (mountpoint) (avg_over_time(system_filesystem_utilization_ratio{cluster="$cluster",k8s_node_name="$host",type!="squashfs"}[$__interval])) * 100')],
             'facets': [('mountpoint', 'mountpoint')]},
            {'title': 'Disk I/O (bytes/s)', 'type': 'timeseries', 'unit': 'Bps',
             'nrql': f"SELECT rate(sum(system.disk.io), 1 second) FROM Metric WHERE {H} FACET direction TIMESERIES",
             'targets': [('{{direction}}', 'sum by (direction) (rate(system_disk_io_bytes_total{cluster="$cluster",k8s_node_name="$host"}[$__rate_interval]))')],
             'facets': [('direction', 'direction')]},
            {'title': 'Disk operations (per second)', 'type': 'timeseries', 'unit': 'iops',
             'nrql': f"SELECT rate(sum(system.disk.operations), 1 second) FROM Metric WHERE {H} FACET direction TIMESERIES",
             'targets': [('{{direction}}', 'sum by (direction) (rate(system_disk_operations_total{cluster="$cluster",k8s_node_name="$host"}[$__rate_interval]))')],
             'facets': [('direction', 'direction')]},
            {'title': 'Disk busy (%) by device', 'type': 'timeseries', 'unit': 'percent',
             'nrql': f"SELECT rate(sum(system.disk.io_time), 1 second) * 100 FROM Metric WHERE {H} FACET device TIMESERIES",
             'targets': [('{{device}}', 'sum by (device) (rate(system_disk_io_time_seconds_total{cluster="$cluster",k8s_node_name="$host"}[$__rate_interval])) * 100')],
             'facets': [('device', 'device')]},
        ]),
        ('Network', [
            {'title': 'Network traffic, all devices (bytes/s)', 'type': 'timeseries', 'unit': 'Bps',
             'nrql': f"SELECT rate(sum(system.network.io), 1 second) FROM Metric WHERE {H} AND device != 'lo' FACET direction TIMESERIES",
             'targets': [('{{direction}}', 'sum by (direction) (rate(system_network_io_bytes_total{cluster="$cluster",k8s_node_name="$host",device!="lo"}[$__rate_interval]))')],
             'facets': [('direction', 'direction')]},
            {'title': 'Network traffic, golden metrics (bytes/s)', 'type': 'timeseries', 'unit': 'Bps',
             'nrql': f"SELECT filter(sum(system.network.io) / sum((endTimestamp - timestamp) / 1000), WHERE direction = 'receive') AS 'Network Traffic Rx', "
                     f"filter(sum(system.network.io) / sum((endTimestamp - timestamp) / 1000), WHERE direction = 'transmit') AS 'Network Traffic Tx' "
                     f"FROM Metric WHERE {H} AND metricName = 'system.network.io' AND device != 'lo' TIMESERIES",
             'targets': [('Network Traffic Rx', 'avg(rate(system_network_io_bytes_total{cluster="$cluster",k8s_node_name="$host",device!="lo",direction="receive"}[$__rate_interval]))'),
                         ('Network Traffic Tx', 'avg(rate(system_network_io_bytes_total{cluster="$cluster",k8s_node_name="$host",device!="lo",direction="transmit"}[$__rate_interval]))')],
             'note': GOLDEN_NETWORK_NOTE},
            {'title': 'Network traffic by device (bytes/s)', 'type': 'timeseries', 'unit': 'Bps',
             'nrql': f"SELECT rate(sum(system.network.io), 1 second) FROM Metric WHERE {H} AND device != 'lo' FACET device, direction LIMIT 20 TIMESERIES",
             'targets': [('{{device}} {{direction}}', top_avg(20, 'sum by (device, direction) (rate(system_network_io_bytes_total{cluster="$cluster",k8s_node_name="$host",device!="lo"}[$__rate_interval]))'))],
             'facets': [('device', 'device'), ('direction', 'direction')]},
            {'title': 'Network packets (per second)', 'type': 'timeseries', 'unit': 'pps',
             'nrql': f"SELECT rate(sum(system.network.packets), 1 second) FROM Metric WHERE {H} AND device != 'lo' FACET direction TIMESERIES",
             'targets': [('{{direction}}', 'sum by (direction) (rate(system_network_packets_total{cluster="$cluster",k8s_node_name="$host",device!="lo"}[$__rate_interval]))')],
             'facets': [('direction', 'direction')]},
            {'title': 'Network errors and dropped packets (per second)', 'type': 'timeseries', 'unit': 'pps',
             'nrql': f"SELECT filter(rate(sum(system.network.errors), 1 second), WHERE metricName = 'system.network.errors') AS 'Errors', "
                     f"filter(rate(sum(system.network.dropped), 1 second), WHERE metricName = 'system.network.dropped') AS 'Dropped' FROM Metric WHERE {H} AND device != 'lo' TIMESERIES",
             'targets': [('Errors', 'sum(rate(system_network_errors_total{cluster="$cluster",k8s_node_name="$host",device!="lo"}[$__rate_interval]))'),
                         ('Dropped', 'sum(rate(system_network_dropped_total{cluster="$cluster",k8s_node_name="$host",device!="lo"}[$__rate_interval]))')]},
        ]),
        ('Processes', [
            {'title': 'Processes by status', 'type': 'timeseries', 'unit': 'short', 'w': 24,
             'nrql': f"SELECT average(system.processes.count) FROM Metric WHERE {H} FACET status TIMESERIES",
             'targets': [('{{status}}', 'avg by (status) (avg_over_time(system_processes_count{cluster="$cluster",k8s_node_name="$host"}[$__interval]))')],
             'facets': [('status', 'status')]},
        ]),
    ],
}

NS = 'k8s_namespace_name=~"$namespace"'

WORKLOADS = {
    'file': 'nr-k8s-workloads',
    'uid': 'nr-k8s-workloads',
    'title': 'New Relic / Kubernetes Workloads',
    'description': 'The New Relic Kubernetes cluster explorer\'s workload, pod and container charts, each panel\'s '
                   'description has the NRQL it matches',
    'variables': ['cluster', 'namespace'],
    'rows': [
        ('Pods', [
            {'title': 'Top 10 pods by CPU usage (cores)', 'type': 'timeseries', 'unit': 'short',
             'nrql': f"SELECT average(k8s.pod.cpu.usage) FROM Metric WHERE {C} FACET k8s.namespace.name, k8s.pod.name LIMIT 10 TIMESERIES",
             'targets': [('{{k8s_namespace_name}}/{{k8s_pod_name}}', top_avg(10, f'avg by (k8s_namespace_name, k8s_pod_name) (avg_over_time(k8s_pod_cpu_usage{{cluster="$cluster",{NS}}}[$__interval]))'))],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.pod.name', 'k8s_pod_name')]},
            {'title': 'Top 10 pods by memory working set', 'type': 'timeseries', 'unit': 'bytes',
             'nrql': f"SELECT average(k8s.pod.memory.working_set) FROM Metric WHERE {C} FACET k8s.namespace.name, k8s.pod.name LIMIT 10 TIMESERIES",
             'targets': [('{{k8s_namespace_name}}/{{k8s_pod_name}}', top_avg(10, f'avg by (k8s_namespace_name, k8s_pod_name) (avg_over_time(k8s_pod_memory_working_set_bytes{{cluster="$cluster",{NS}}}[$__interval]))'))],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.pod.name', 'k8s_pod_name')]},
            {'title': 'Top 10 pods by network received (bytes/s)', 'type': 'timeseries', 'unit': 'Bps',
             'nrql': f"SELECT rate(sum(k8s.pod.network.io), 1 second) FROM Metric WHERE {C} AND direction = 'receive' FACET k8s.namespace.name, k8s.pod.name LIMIT 10 TIMESERIES",
             'targets': [('{{k8s_namespace_name}}/{{k8s_pod_name}}', top_avg(10, f'sum by (k8s_namespace_name, k8s_pod_name) (rate(k8s_pod_network_io_bytes_total{{cluster="$cluster",{NS},direction="receive"}}[$__rate_interval]))'))],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.pod.name', 'k8s_pod_name')]},
            {'title': 'Top 10 pods by network transmitted (bytes/s)', 'type': 'timeseries', 'unit': 'Bps',
             'nrql': f"SELECT rate(sum(k8s.pod.network.io), 1 second) FROM Metric WHERE {C} AND direction = 'transmit' FACET k8s.namespace.name, k8s.pod.name LIMIT 10 TIMESERIES",
             'targets': [('{{k8s_namespace_name}}/{{k8s_pod_name}}', top_avg(10, f'sum by (k8s_namespace_name, k8s_pod_name) (rate(k8s_pod_network_io_bytes_total{{cluster="$cluster",{NS},direction="transmit"}}[$__rate_interval]))'))],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.pod.name', 'k8s_pod_name')]},
            {'title': 'Top 10 pods by filesystem usage', 'type': 'timeseries', 'unit': 'bytes',
             'nrql': f"SELECT average(k8s.pod.filesystem.usage) FROM Metric WHERE {C} FACET k8s.namespace.name, k8s.pod.name LIMIT 10 TIMESERIES",
             'targets': [('{{k8s_namespace_name}}/{{k8s_pod_name}}', top_avg(10, f'avg by (k8s_namespace_name, k8s_pod_name) (avg_over_time(k8s_pod_filesystem_capacity_bytes{{cluster="$cluster",{NS}}}[$__interval]) - avg_over_time(k8s_pod_filesystem_available_bytes{{cluster="$cluster",{NS}}}[$__interval]))'))],
             'note': 'otel-node sends New Relic k8s.pod.filesystem.usage as capacity - available, the usage of the node\'s filesystem the pod uses, '
                     'see metricsgeneration/filesystem_usage. VictoriaMetrics has kubelet\'s value, the pod\'s writable layer, as k8s_pod_filesystem_usage_bytes',
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.pod.name', 'k8s_pod_name')]},
            {'title': 'Pods by phase', 'type': 'timeseries', 'unit': 'short',
             'nrql': pods_in_phase_nrql() + ' TIMESERIES',
             'targets': pods_in_phase('$__interval')},
        ]),
        ('Containers', [
            {'title': 'Top 10 containers by CPU limit utilisation (%)', 'type': 'timeseries', 'unit': 'percent',
             'nrql': f"SELECT average(k8s.container.cpu_limit_utilization) * 100 FROM Metric WHERE {C} FACET k8s.namespace.name, k8s.pod.name, k8s.container.name LIMIT 10 TIMESERIES",
             'targets': [('{{k8s_namespace_name}}/{{k8s_pod_name}}/{{k8s_container_name}}', '(' + top_avg(10, f'avg by (k8s_namespace_name, k8s_pod_name, k8s_container_name) (avg_over_time(k8s_container_cpu_limit_utilization_ratio{{cluster="$cluster",{NS}}}[$__interval]))') + ') * 100')],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.pod.name', 'k8s_pod_name'), ('k8s.container.name', 'k8s_container_name')]},
            {'title': 'Top 10 containers by memory working set', 'type': 'timeseries', 'unit': 'bytes',
             'nrql': f"SELECT average(container.memory.working_set) FROM Metric WHERE {C} FACET k8s.namespace.name, k8s.pod.name, k8s.container.name LIMIT 10 TIMESERIES",
             'targets': [('{{k8s_namespace_name}}/{{k8s_pod_name}}/{{k8s_container_name}}', top_avg(10, f'avg by (k8s_namespace_name, k8s_pod_name, k8s_container_name) (avg_over_time(container_memory_working_set_bytes{{cluster="$cluster",{NS},k8s_container_name!=""}}[$__interval]))'))],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.pod.name', 'k8s_pod_name'), ('k8s.container.name', 'k8s_container_name')]},
            {'title': 'Container restarts', 'type': 'table', 'unit': 'short',
             'nrql': f"SELECT latest(k8s.container.restarts) AS 'Restarts' FROM Metric WHERE {C} AND k8s.container.restarts > 0 FACET k8s.namespace.name, k8s.pod.name, k8s.container.name LIMIT MAX",
             'targets': [('Restarts', f'max by (k8s_namespace_name, k8s_pod_name, k8s_container_name) (last_over_time(k8s_container_restarts{{cluster="$cluster",{NS}}}[$__range])) > 0')],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.pod.name', 'k8s_pod_name'), ('k8s.container.name', 'k8s_container_name')]},
            {'title': 'Containers not ready', 'type': 'table', 'unit': 'short',
             'nrql': f"SELECT latest(k8s.container.ready) AS 'Ready' FROM Metric WHERE {C} AND metricName = 'k8s.container.ready' AND k8s.container.ready = 0 FACET k8s.namespace.name, k8s.pod.name, k8s.container.name LIMIT MAX",
             'targets': [('Ready', f'min by (k8s_namespace_name, k8s_pod_name, k8s_container_name) (last_over_time(k8s_container_ready{{cluster="$cluster",{NS}}}[$__range])) == 0')],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.pod.name', 'k8s_pod_name'), ('k8s.container.name', 'k8s_container_name')]},
        ]),
        ('Workloads', [
            {'title': 'Deployments', 'type': 'table', 'unit': 'short',
             'nrql': f"SELECT latest(k8s.deployment.desired) AS 'Desired', latest(k8s.deployment.available) AS 'Available' FROM Metric WHERE {C} FACET k8s.namespace.name, k8s.deployment.name LIMIT MAX",
             'targets': [('Desired', f'max by (k8s_namespace_name, k8s_deployment_name) (last_over_time(k8s_deployment_desired{{cluster="$cluster",{NS}}}[$__range]))'),
                         ('Available', f'max by (k8s_namespace_name, k8s_deployment_name) (last_over_time(k8s_deployment_available{{cluster="$cluster",{NS}}}[$__range]))')],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.deployment.name', 'k8s_deployment_name')]},
            {'title': 'StatefulSets', 'type': 'table', 'unit': 'short', 'w': 12,
             'nrql': f"SELECT latest(k8s.statefulset.desired_pods) AS 'Desired', latest(k8s.statefulset.ready_pods) AS 'Ready' FROM Metric WHERE {C} FACET k8s.namespace.name, k8s.statefulset.name LIMIT MAX",
             'targets': [('Desired', f'max by (k8s_namespace_name, k8s_statefulset_name) (last_over_time(k8s_statefulset_desired_pods{{cluster="$cluster",{NS}}}[$__range]))'),
                         ('Ready', f'max by (k8s_namespace_name, k8s_statefulset_name) (last_over_time(k8s_statefulset_ready_pods{{cluster="$cluster",{NS}}}[$__range]))')],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.statefulset.name', 'k8s_statefulset_name')]},
            {'title': 'DaemonSets', 'type': 'table', 'unit': 'short', 'w': 12,
             'nrql': f"SELECT latest(k8s.daemonset.desired_scheduled_nodes) AS 'Desired', latest(k8s.daemonset.ready_nodes) AS 'Ready' FROM Metric WHERE {C} FACET k8s.namespace.name, k8s.daemonset.name LIMIT MAX",
             'targets': [('Desired', f'max by (k8s_namespace_name, k8s_daemonset_name) (last_over_time(k8s_daemonset_desired_scheduled_nodes{{cluster="$cluster",{NS}}}[$__range]))'),
                         ('Ready', f'max by (k8s_namespace_name, k8s_daemonset_name) (last_over_time(k8s_daemonset_ready_nodes{{cluster="$cluster",{NS}}}[$__range]))')],
             'facets': [('k8s.namespace.name', 'k8s_namespace_name'), ('k8s.daemonset.name', 'k8s_daemonset_name')]},
        ]),
    ],
}

DASHBOARDS = [CLUSTER, HOST, WORKLOADS]


def nrql_text(panel, **values):
    """The panel's NRQL with the placeholders set, and LIMIT MAX for a FACET without a LIMIT, which returns 10 facets."""
    query = panel['nrql'].format(**values) if values else panel['nrql']
    if ' FACET ' in query and ' LIMIT ' not in query:
        query = query.replace(' TIMESERIES', ' LIMIT MAX TIMESERIES') if query.endswith(' TIMESERIES') else query + ' LIMIT MAX'
    return query


def is_rate(panel):
    """Rates of counters differ by up to 10% over short windows, see README.md."""
    return any('rate(' in expr for _, expr in panel['targets'])
