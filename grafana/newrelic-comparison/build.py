#!/usr/bin/env python3
"""Generate the New Relic comparison dashboards from panels.py, and the New Relic UI pages' dashboards from the
metrics tests, see build_pages.py and README.md.

Usage: build.py [output directory], default ../grafana/dashboards/newrelic
"""

import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from panels import DASHBOARDS, nrql_text  # noqa: E402

DS = {'type': 'prometheus', 'uid': '${ds}'}
SIZES = {'stat': (4, 4), 'timeseries': (12, 8), 'table': (24, 8)}


def cluster_variable(metric):
    query = f'label_values({metric}, cluster)'
    return {'name': 'cluster', 'label': 'Cluster', 'type': 'query', 'datasource': DS,
            'query': {'query': query, 'refId': 'cluster'}, 'definition': query, 'refresh': 2, 'sort': 1}


# The Kubernetes dashboards' clusters have nodes, the host dashboards' clusters have hosts: Kubernetes nodes, or VMs
# with the host collectors, whose cluster is their hostGroup
HOST_CLUSTER = cluster_variable('system_cpu_utilization_ratio')

VARIABLES = {
    'cluster': cluster_variable('k8s_node_cpu_usage'),
    'host': {'name': 'host', 'label': 'Host', 'type': 'query', 'datasource': DS,
             'query': {'query': 'label_values(system_cpu_utilization_ratio{cluster="$cluster"}, k8s_node_name)', 'refId': 'host'},
             'definition': 'label_values(system_cpu_utilization_ratio{cluster="$cluster"}, k8s_node_name)', 'refresh': 2, 'sort': 1},
    'namespace': {'name': 'namespace', 'label': 'Namespace', 'type': 'query', 'datasource': DS,
                  'query': {'query': 'label_values(k8s_pod_phase{cluster="$cluster"}, k8s_namespace_name)', 'refId': 'namespace'},
                  'definition': 'label_values(k8s_pod_phase{cluster="$cluster"}, k8s_namespace_name)', 'refresh': 2, 'sort': 1,
                  'multi': True, 'includeAll': True, 'allValue': '.*', 'current': {'text': 'All', 'value': '$__all'}},
}


def description(panel):
    """The NRQL to use in New Relic, with the dashboard's variables, and the panel's note."""
    nrql = nrql_text(panel, cluster='$cluster', host='$host')
    text = f'New Relic NRQL:\n\n```\n{nrql}\n```'
    if 'namespace' in ' '.join(expr for _, expr in panel['targets']):
        text += '\n\nThe NRQL isn\'t filtered by the Namespace variable, add `AND k8s.namespace.name IN (...)` to filter it.'
    if panel.get('note'):
        text += f"\n\n{panel['note']}"
    return text


def unit(u):
    return 'none' if u == 'short' else u


def targets(panel, instant):
    out = []
    for i, (legend, expr) in enumerate(panel['targets']):
        target = {'refId': chr(ord('A') + i), 'datasource': DS, 'expr': expr, 'legendFormat': legend,
                  'range': not instant, 'instant': instant}
        if panel['type'] == 'table':
            target['format'] = 'table'
        out.append(target)
    return out


def table_transformations(panel):
    """Merge the queries' results into one row per facet, with a column for each query."""
    rename = {}
    for i, (legend, _) in enumerate(panel['targets']):
        rename['Value' if len(panel['targets']) == 1 else f'Value #{chr(ord("A") + i)}'] = legend
    for nr, label in panel.get('facets', []):
        rename[label] = nr
    return [{'id': 'merge', 'options': {}},
            {'id': 'organize', 'options': {'excludeByName': {'Time': True}, 'renameByName': rename}}]


def panel_json(panel, pid, x, y, w, h):
    kind = panel['type']
    instant = kind in ('stat', 'table')
    out = {'id': pid, 'type': kind, 'title': panel['title'], 'description': description(panel), 'datasource': DS,
           'gridPos': {'x': x, 'y': y, 'w': w, 'h': h}, 'targets': targets(panel, instant),
           'fieldConfig': {'defaults': {'unit': unit(panel['unit'])}, 'overrides': []}}
    if kind == 'stat':
        out['options'] = {'reduceOptions': {'calcs': ['lastNotNull'], 'fields': '', 'values': False},
                          'colorMode': 'value', 'graphMode': 'none', 'textMode': 'value', 'justifyMode': 'center'}
        out['fieldConfig']['defaults']['color'] = {'mode': 'fixed', 'fixedColor': 'text'}
        out['fieldConfig']['defaults']['decimals'] = 0 if panel['unit'] == 'short' and 'cores' not in panel['title'].lower() else 2
    elif kind == 'timeseries':
        out['options'] = {'legend': {'displayMode': 'table', 'placement': 'bottom', 'calcs': ['mean', 'lastNotNull', 'max']},
                          'tooltip': {'mode': 'multi', 'sort': 'desc'}}
        custom = {'lineWidth': 1, 'fillOpacity': 10, 'showPoints': 'never', 'spanNulls': True}
        if panel.get('stack'):
            custom.update({'stacking': {'mode': 'normal', 'group': 'A'}, 'fillOpacity': 40})
        out['fieldConfig']['defaults']['custom'] = custom
    else:
        out['transformations'] = table_transformations(panel)
        out['options'] = {'showHeader': True, 'cellHeight': 'sm', 'footer': {'show': False}}
        out['fieldConfig']['overrides'] = [
            {'matcher': {'id': 'byName', 'options': name}, 'properties': [{'id': 'unit', 'value': unit(u)}]}
            for name, u in panel.get('units', {}).items()]
    return out


def dashboard_json(dashboard):
    panels, pid, y = [], 1, 0
    for row_title, row_panels in dashboard['rows']:
        panels.append({'id': pid, 'type': 'row', 'title': row_title, 'collapsed': False,
                       'gridPos': {'x': 0, 'y': y, 'w': 24, 'h': 1}, 'panels': []})
        pid, y, x, row_h = pid + 1, y + 1, 0, 0
        for panel in row_panels:
            w, h = panel.get('w', SIZES[panel['type']][0]), panel.get('h', SIZES[panel['type']][1])
            if x + w > 24:
                x, y, row_h = 0, y + row_h, 0
            panels.append(panel_json(panel, pid, x, y, w, h))
            pid, x, row_h = pid + 1, x + w, max(row_h, h)
        y += row_h
    # No current data source, so Grafana's default, datasources.default, is selected
    variables = [{'name': 'ds', 'label': 'Data source', 'type': 'datasource', 'query': 'prometheus', 'hide': 0}]
    host = 'host' in dashboard['variables']
    variables += [HOST_CLUSTER if v == 'cluster' and host else VARIABLES[v] for v in dashboard['variables']]
    return {
        'uid': dashboard['uid'], 'title': dashboard['title'], 'description': dashboard['description'],
        'tags': ['newrelic-comparison', 'opentelemetry'], 'timezone': 'browser', 'editable': True,
        'schemaVersion': 39, 'version': 1, 'refresh': '1m', 'time': {'from': 'now-1h', 'to': 'now'},
        'graphTooltip': 1, 'templating': {'list': variables}, 'annotations': {'list': []},
        'links': [{'title': 'New Relic comparison', 'type': 'dashboards', 'tags': ['newrelic-comparison'],
                   'asDropdown': True, 'includeVars': True, 'keepTime': True}],
        'panels': panels,
    }


def main():
    out_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                                 '../grafana/dashboards/newrelic')
    os.makedirs(out_dir, exist_ok=True)
    for dashboard in DASHBOARDS:
        path = os.path.join(out_dir, dashboard['file'] + '.json')
        with open(path, 'w') as f:
            json.dump(dashboard_json(dashboard), f, indent=2)
            f.write('\n')
        print(f'Written {path}')
    import build_pages
    build_pages.main()


if __name__ == '__main__':
    main()
