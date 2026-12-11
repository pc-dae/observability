#!/usr/bin/env python3
"""Generate a dashboard for each New Relic UI page from the metrics tests, see README.md.

The panels are the tests in ../../metrics-tests/victoria-metrics/<page>.json, with the NRQL from
../../metrics-tests/newrelic/<page>.json in their descriptions, so the dashboards and the tests use the same queries.

Usage: build_pages.py [output directory], default ../grafana/dashboards/newrelic
"""

import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TESTS = os.path.join(HERE, '../../metrics-tests')
DS = {'type': 'prometheus', 'uid': '${ds}'}

# The New Relic UI pages, see the metrics-tests README for their links
PAGES = {
    'pod_overview': ('Kubernetes Pod Overview', 'The Kubernetes cluster explorer\'s pod overview'),
    'container_overview': ('Container Overview', 'The Kubernetes cluster explorer\'s container overview'),
    'container_metrics': ('Container Metrics', 'The Kubernetes cluster explorer\'s container metrics'),
    'host_metrics': ('Host Metrics', 'The infrastructure host summary\'s metrics tab'),
    'host_network': ('Host Network', 'The infrastructure host\'s network page'),
    'host_processes': ('Host Processes', 'The infrastructure host\'s processes page'),
    'host_storage': ('Host Storage', 'The infrastructure host\'s storage page'),
    'host_system': ('Host System', 'The infrastructure host\'s system page'),
    'k8s_node_overview': ('Kubernetes Node Overview', 'The infrastructure host summary\'s Kubernetes node overview'),
    'host_root_cause': ('Host Root Cause', 'The host\'s root cause analysis, anomaly and incident response'),
}

SIZES = {'stat': (6, 4), 'timeseries': (12, 8), 'table': (24, 8)}


def query_variable(name, label, query, regex=''):
    return {'name': name, 'label': label, 'type': 'query', 'datasource': DS, 'refresh': 2, 'sort': 1, 'regex': regex,
            'query': {'query': query, 'refId': name}, 'definition': query}


def busiest_process(name, label, by):
    """The pid of the host's busiest process over the dashboard's time range, by is the MetricsQL to rank them by."""
    return query_variable(name, label, f'query_result(topk(1, {by}))', '/process_pid="([0-9]+)"/')


HOST = 'cluster="$cluster",k8s_node_name="$host"'


HOST_CLUSTER = query_variable('cluster', 'Cluster', 'label_values(system_cpu_utilization_ratio, cluster)')

VARIABLES = {
    'cluster': query_variable('cluster', 'Cluster', 'label_values(k8s_node_cpu_usage, cluster)'),
    'host': query_variable('host', 'Host', 'label_values(system_cpu_utilization_ratio{cluster="$cluster"}, k8s_node_name)'),
    'namespace': query_variable('namespace', 'Namespace', 'label_values(k8s_pod_phase{cluster="$cluster"}, k8s_namespace_name)'),
    'pod': query_variable('pod', 'Pod', 'label_values(k8s_pod_phase{cluster="$cluster",k8s_namespace_name="$namespace"}, k8s_pod_name)'),
    'container': query_variable('container', 'Container',
                                'label_values(k8s_container_ready{cluster="$cluster",k8s_namespace_name="$namespace",k8s_pod_name="$pod"}, k8s_container_name)'),
    'net_if': query_variable('net_if', 'Network interface',
                             'label_values(system_network_io_bytes_total{cluster="$cluster",k8s_node_name="$host",device!="lo"}, device)'),
    'mount_point': query_variable('mount_point', 'Mount point',
                                  'label_values(system_filesystem_utilization_ratio{cluster="$cluster",k8s_node_name="$host"}, mountpoint)'),
    'disk_mount_point': {'name': 'disk_mount_point', 'label': 'Disk mount point', 'type': 'constant', 'query': '/sysroot', 'hide': 2},
    'process_pid': busiest_process('process_pid', 'Process (CPU)',
                                   f'avg by (process_pid) (avg_over_time(process_cpu_utilization_ratio{{{HOST}}}[$__range]))'),
    'read_process_pid': busiest_process('read_process_pid', 'Process (reads)',
                                        f'sum by (process_pid) (rate(process_disk_io_bytes_total{{{HOST},direction="read"}}[$__range]))'),
    'write_process_pid': busiest_process('write_process_pid', 'Process (writes)',
                                         f'sum by (process_pid) (rate(process_disk_io_bytes_total{{{HOST},direction="write"}}[$__range]))'),
    'fd_process_pid': busiest_process('fd_process_pid', 'Process (file descriptors)',
                                      f'avg by (process_pid) (avg_over_time(process_open_file_descriptors{{{HOST}}}[$__range]))'),
    'threads_process_pid': busiest_process('threads_process_pid', 'Process (threads)',
                                           f'avg by (process_pid) (avg_over_time(process_threads{{{HOST}}}[$__range]))'),
}
ORDER = list(VARIABLES)

NRQL_VARIABLES = {'cluster': '$cluster', 'host': '$host', 'label': '$host', 'namespace': '$namespace', 'pod': '$pod',
                  'container': '$container', 'net_if': '$net_if', 'mount_point': '$mount_point',
                  'disk_mount_point': '/sysroot', 'guid': '<entity.guid>', 'cpu_max': '100', 'memory_max': '100',
                  'storage_max': '100', 'cpu_throttling_max': '100'}
for prefix in ('', 'read_', 'write_', 'fd_', 'threads_'):
    NRQL_VARIABLES[prefix + 'process_pid'] = f'${prefix}process_pid'
    NRQL_VARIABLES[prefix + 'process_name'] = f'<{prefix}process name>'
    NRQL_VARIABLES[prefix + 'process_filter'] = f'process.pid = ${prefix}process_pid'


def load(directory, page):
    path = os.path.join(TESTS, directory, page + '.json')
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return json.load(f)


def description(nr, vm):
    nrql = nr['nrql'].format(**NRQL_VARIABLES)
    text = (f'New Relic NRQL, `<entity.guid>` is the New Relic entity\'s GUID:\n\n```\n{nrql}\n```\n\n'
            f"Metrics test `{nr['id']}`, see the observability repository's metrics-tests.")
    for key in ('note', 'unsupported'):
        if vm.get(key):
            text += f'\n\n{vm[key]}'
    return text


def promql(expr):
    """The test's MetricsQL as PromQL, so the dashboards work with Mimir as well as VictoriaMetrics. The tests keep
    their MetricsQL, which run-tests.py compares with New Relic exactly."""
    sel = r'([a-z_]+\{[^}]*\}\[[^\]]+\])'
    # The last increase, irate times the samples' interval
    expr = re.sub(r'irate\(' + sel + r'\) \* scrape_interval\(\1\)', r'idelta(\1)', expr)
    # The increase over the window, per second when divided by the window
    expr = re.sub(r'rollup_increase\(' + sel + r', "\w+"\)\) / \$window', r'rate(\1))', expr)
    expr = re.sub(r'rollup_increase\(' + sel + r', "\w+"\)', r'increase(\1)', expr)
    # The last increase over one minute, PromQL needs two samples in the window and the hosts send one a minute
    expr = re.sub(r'increase\(' + sel.replace(r'\[[^\]]+\]', r'\[1m\]') + r'\)',
                  lambda m: f'idelta({m.group(1)[:-4]}[2m])', expr)
    # MetricsQL's implicit subquery
    return re.sub(r'\)\[(\$window|\$__range|\$__interval)\]', r')[\1:]', expr)


def grafana_expr(expr, kind):
    """The test's query with Grafana's interval: the rate interval for a chart, which has at least two of the hosts'
    one minute samples, and the time range for a stat or table."""
    expr = promql(expr)
    if kind == 'timeseries':
        return expr.replace('[$window', '[$__rate_interval').replace('$window', '($__rate_interval_ms / 1000)')
    return expr.replace('[$window', '[$__range').replace('$window', '$__range_s')


def panel_json(nr, vm, pid, x, y, w, h):
    kind = vm.get('panel', 'timeseries')
    exprs = vm['metricsql'] if isinstance(vm.get('metricsql'), dict) else {vm.get('legend', nr['title']): vm.get('metricsql', '')}
    instant = kind != 'timeseries'
    targets = []
    for i, (legend, expr) in enumerate(exprs.items()):
        target = {'refId': chr(ord('A') + i), 'datasource': DS, 'expr': grafana_expr(expr, kind),
                  'legendFormat': vm.get('legend', legend) if len(exprs) == 1 else legend, 'range': not instant, 'instant': instant}
        if kind == 'table':
            target['format'] = 'table'
        targets.append(target)
    out = {'id': pid, 'type': kind, 'title': nr['title'], 'description': description(nr, vm), 'datasource': DS,
           'gridPos': {'x': x, 'y': y, 'w': w, 'h': h}, 'targets': targets,
           'fieldConfig': {'defaults': {'unit': vm.get('unit', 'none')}, 'overrides': []}}
    if kind == 'stat':
        out['options'] = {'reduceOptions': {'calcs': ['lastNotNull'], 'fields': '', 'values': False},
                          'colorMode': 'value', 'graphMode': 'none', 'textMode': 'auto', 'justifyMode': 'center'}
        out['fieldConfig']['defaults']['color'] = {'mode': 'fixed', 'fixedColor': 'text'}
    elif kind == 'timeseries':
        out['options'] = {'legend': {'displayMode': 'table', 'placement': 'bottom', 'calcs': ['mean', 'lastNotNull', 'max']},
                          'tooltip': {'mode': 'multi', 'sort': 'desc'}}
        out['fieldConfig']['defaults']['custom'] = {'lineWidth': 1, 'fillOpacity': 10, 'showPoints': 'never', 'spanNulls': True}
    else:
        out['transformations'] = [{'id': 'merge', 'options': {}},
                                  {'id': 'organize', 'options': {'excludeByName': {'Time': True, '__name__': True}}}]
        out['options'] = {'showHeader': True, 'cellHeight': 'sm', 'footer': {'show': False}}
    if vm.get('unsupported') and not vm.get('metricsql'):
        out.update({'type': 'text', 'options': {'mode': 'markdown', 'content': f"Not in VictoriaMetrics: {vm['unsupported']}"}})
        out.pop('targets')
    return out


def dashboard_json(page, title, purpose):
    nr_tests, vm_tests = load('newrelic', page), {t['id']: t for t in load('victoria-metrics', page)}
    panels, pid, x, y, row_h = [], 1, 0, 0, 0
    used = set()
    for nr in nr_tests:
        vm = vm_tests.get(nr['id'])
        if not vm:
            continue
        kind = vm.get('panel', 'timeseries')
        w, h = SIZES[kind]
        if x + w > 24:
            x, y, row_h = 0, y + row_h, 0
        panels.append(panel_json(nr, vm, pid, x, y, w, h))
        exprs = ' '.join(vm['metricsql'].values() if isinstance(vm.get('metricsql'), dict) else [vm.get('metricsql', '')])
        used.update(v for v in ORDER if re.search(r'\$' + v + r'\b', exprs))
        pid, x, row_h = pid + 1, x + w, max(row_h, h)
    # The variables the queries use, and those the variables' own queries use
    needed = set(used) | {'cluster'}
    if needed & {'pod', 'container'}:
        needed |= {'namespace', 'pod'}
    if needed & {'net_if', 'mount_point', 'process_pid', 'read_process_pid', 'write_process_pid', 'fd_process_pid', 'threads_process_pid'}:
        needed.add('host')
    # No current data source, so Grafana's default, datasources.default, is selected
    variables = [{'name': 'ds', 'label': 'Data source', 'type': 'datasource', 'query': 'prometheus', 'hide': 0}]
    # A host dashboard's clusters have hosts: Kubernetes nodes, or VMs with the host collectors
    cluster = HOST_CLUSTER if 'host' in needed else VARIABLES['cluster']
    variables += [cluster if v == 'cluster' else VARIABLES[v] for v in ORDER if v in needed]
    return {
        'uid': 'nr-' + page.replace('_', '-'), 'title': f'New Relic / {title}',
        'description': f'{purpose}, the panels are the metrics tests\' MetricsQL, each description has the NRQL',
        'tags': ['newrelic-comparison', 'opentelemetry'], 'timezone': 'browser', 'editable': True,
        'schemaVersion': 39, 'version': 1, 'refresh': '1m', 'time': {'from': 'now-1h', 'to': 'now'},
        'graphTooltip': 1, 'templating': {'list': variables}, 'annotations': {'list': []},
        'links': [{'title': 'New Relic comparison', 'type': 'dashboards', 'tags': ['newrelic-comparison'],
                   'asDropdown': True, 'includeVars': True, 'keepTime': True}],
        'panels': panels,
    }


def main():
    out_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, '../grafana/dashboards/newrelic')
    os.makedirs(out_dir, exist_ok=True)
    for page, (title, purpose) in PAGES.items():
        if not load('victoria-metrics', page):
            print(f'Skipping {page}, no metrics-tests/victoria-metrics/{page}.json')
            continue
        path = os.path.join(out_dir, f"nr-{page.replace('_', '-')}.json")
        with open(path, 'w') as f:
            json.dump(dashboard_json(page, title, purpose), f, indent=2)
            f.write('\n')
        print(f'Written {path}')


if __name__ == '__main__':
    main()
