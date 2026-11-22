#!/usr/bin/env python3
"""Run the metrics tests against New Relic, VictoriaMetrics or both, see README.md.

Each page's tests are in newrelic/<page>.json, the NRQL behind the New Relic UI page's panels, and
victoria-metrics/<page>.json, the equivalent MetricsQL, with the same test IDs. host/<page>.json maps tests to values
measured on the host by host/collect.sh, run in the debug pod, see --validate-host.

Usage: run-tests.py [--backend newrelic|victoria-metrics|compare] [--page <page>[,<page>...]] [--test <id>]
                    [--cluster <name>] [--host <node>] [--namespace <ns>] [--pod <pod>] [--container <container>]
                    [--net-if <interface>] [--mount-point <path>] [--process-pid <pid>] [--window <minutes>]
                    [--vm-url <url>] [--ca <file>] [--validate-host] [--verbose] [--fail-fast]
"""

import argparse
import glob
import json
import os
import re
import ssl
import subprocess
import sys
import time
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
NERDGRAPH = {'eu': 'https://api.eu.newrelic.com/graphql', 'us': 'https://api.newrelic.com/graphql'}

# The entity each page's tests are about, its entity.guid is {guid} in the NRQL
PAGE_ENTITY = {
    'pod_overview': 'pod', 'container_overview': 'container', 'container_metrics': 'container', 'cluster': None,
}
ENTITY_QUERY = {
    'host': "SELECT uniques(entity.guid) FROM Metric WHERE k8s.cluster.name = '{cluster}' AND host.name = '{host}' "
            "AND metricName = 'system.cpu.utilization' LIMIT MAX",
    'pod': "SELECT uniques(entity.guid) FROM Metric WHERE metricName = 'kube_pod_info' AND k8s.cluster.name = '{cluster}' "
           "AND k8s.namespace.name = '{namespace}' AND k8s.pod.name = '{pod}' LIMIT 1",
    'container': "SELECT uniques(entity.guid) FROM Metric WHERE k8s.cluster.name = '{cluster}' AND k8s.namespace.name = "
                 "'{namespace}' AND k8s.pod.name = '{pod}' AND k8s.container.name = '{container}' LIMIT MAX",
}


# --- New Relic ---------------------------------------------------------------------------------------------------

def nr_credentials():
    key, account = os.environ.get('NEW_RELIC_API_KEY'), os.environ.get('NEW_RELIC_ACCOUNT_ID')
    region = os.environ.get('NEW_RELIC_REGION', 'eu')
    if not key or not account:
        path = os.environ.get('NEW_RELIC_CREDENTIALS', os.path.join(HERE, '../data/.newrelic/credentials.json'))
        with open(path) as f:
            profile = json.load(f)['default']
        key, account, region = profile['apiKey'], profile['accountID'], profile.get('region', region)
    return key, int(account), region.lower()


def nrql(query, creds):
    key, account, region = creds
    body = json.dumps({'query': 'query($a:Int!,$q:Nrql!){actor{account(id:$a){nrql(query:$q, timeout:120){results}}}}',
                       'variables': {'a': account, 'q': query}}).encode()
    req = urllib.request.Request(NERDGRAPH[region], body, {'API-Key': key, 'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=150) as resp:
        data = json.load(resp)
    if data.get('errors'):
        raise RuntimeError(data['errors'][0].get('message'))
    return data['data']['actor']['account']['nrql']['results']


# --- VictoriaMetrics -----------------------------------------------------------------------------------------------

def metricsql(query, url, at, context):
    params = urllib.parse.urlencode({'query': query, 'time': at})
    with urllib.request.urlopen(f'{url}/api/v1/query?{params}', timeout=120, context=context) as resp:
        data = json.load(resp)
    if data.get('status') != 'success':
        raise RuntimeError(data.get('error'))
    return [(r['metric'], float(r['value'][1])) for r in data['data']['result']]


def vm_substitute(expr, values):
    """$name placeholders, the same names as the Grafana dashboards' variables, longest first."""
    for name in sorted(values, key=len, reverse=True):
        expr = expr.replace('$' + name, str(values[name]))
    return expr


# --- Values and checks ---------------------------------------------------------------------------------------------

def numeric(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def nr_value(rows, field=None):
    """The value the shell tests used: the named field, else the first value, of the first row."""
    if not rows:
        return None
    row = rows[0]
    if field and field in row:
        return row[field]
    for name, value in row.items():
        if name != 'facet':
            return value
    return None


def nr_named_values(rows):
    """{alias: value} of the first row's numeric values."""
    return {k: v for k, v in (rows[0].items() if rows else []) if numeric(v) and k != 'facet'}


def check(test, value, rows):
    """(passed, message) for the test's check, value is the extracted value, rows the result list."""
    kind, args = test['check'], test.get('resolved_args', test['args'])
    if kind in ('query_returns_list', 'query_returns_list_containing', 'facets_present'):
        return (rows is not None, f'{len(rows or [])} rows')
    if not numeric(value):
        return (False, f'no numeric result, got {value!r}')
    bounds = [a for a in args if re.fullmatch(r'-?[0-9.]+', str(a))]
    if kind == 'number_gte_zero':
        return (value >= 0, f'{value:.6g}')
    if kind == 'number_gt_zero':
        return (value > 0, f'{value:.6g}')
    if kind == 'number_eq':
        return (bounds and value == float(bounds[0]), f'{value:.6g}, expected {bounds[0] if bounds else "?"}')
    if kind in ('number_in_healthy_range', 'number_in_range') and len(bounds) >= 2:
        lo, hi = float(bounds[0]), float(bounds[1])
        return (lo <= value <= hi, f'{value:.6g}, expected {lo:g} to {hi:g}')
    return (value >= 0, f'{value:.6g}')


def field_of(test):
    """The field a check reads, its last non numeric argument."""
    fields = [a for a in test.get('resolved_args', test['args']) if not re.fullmatch(r'-?[0-9.]+', str(a))]
    return fields[-1] if fields else None


# --- Host values, from the debug pod -------------------------------------------------------------------------------

def host_values(args, values):
    """Run host/collect.sh in the debug pod on the host, see host/debug-pod.sh, it prints the host's values as JSON.
    The processes are passed in the order of collect.sh's process.pid0 to pid4."""
    got = subprocess.run(['kubectl', 'get', 'pod', '-n', args.debug_namespace, args.debug_pod, '-o', 'jsonpath={.spec.nodeName}'],
                         capture_output=True, text=True)
    node = got.stdout
    if node != args.host:
        context = subprocess.run(['kubectl', 'config', 'current-context'], capture_output=True, text=True).stdout.strip()
        raise RuntimeError(f'the {args.debug_namespace}/{args.debug_pod} pod is on {node or "no node"}, not {args.host}, '
                           f'in kubectl context {context or "none"} ({got.stderr.strip() or "found"}), check KUBECONFIG '
                           f'is the cluster\'s or deploy the pod with host/debug-pod.sh {args.host}')
    script = open(os.path.join(HERE, 'host', 'collect.sh')).read()
    pids = [str(values[p + 'process_pid']) for p in ('', 'read_', 'write_', 'fd_', 'threads_')]
    cmd = ['kubectl', 'exec', '-i', '-n', args.debug_namespace, args.debug_pod, '--', 'bash', '-s', '--',
           args.pod, args.container, args.namespace, args.net_if, args.mount_point, args.disk_device] + pids
    out = subprocess.run(cmd, input=script, capture_output=True, text=True, timeout=180)
    if out.returncode != 0:
        raise RuntimeError(f'collect.sh failed: {out.stderr.strip()[-500:]}')
    return json.loads(out.stdout)


def host_value(spec, facts):
    """A host value from host/<page>.json's expression, e.g. "memory.used_bytes" or "fs.used_bytes / fs.total_bytes * 100".
    A spec with vm_counter is compared with that VictoriaMetrics counter rather than the test's value, see README.md."""
    expr = spec if isinstance(spec, str) else spec['value']
    names = sorted(set(re.findall(r'[A-Za-z_][A-Za-z0-9_.]*', expr)), key=len, reverse=True)
    for name in names:
        if name not in facts:
            return None
        expr = expr.replace(name, repr(float(facts[name])))
    return eval(expr, {'__builtins__': {}})  # only numbers and operators remain


def default_pod(args, creds, since, until, use_nr):
    """The node-collector pod on the host, from kubectl, else New Relic."""
    out = subprocess.run(['kubectl', 'get', 'pods', '-n', args.namespace, '--field-selector', f'spec.nodeName={args.host}',
                          '-l', 'app=node-collector', '-o', 'jsonpath={.items[*].metadata.name}'],
                         capture_output=True, text=True)
    pods = [p for p in out.stdout.split() if p.startswith('node-collector')]
    if pods:
        return pods[0]
    if use_nr:
        rows = nrql(f"SELECT latest(k8s.pod.name) AS p FROM Metric WHERE metricName = 'kube_pod_info' AND k8s.cluster.name = "
                    f"'{args.cluster}' AND k8s.node.name = '{args.host}' AND k8s.pod.name LIKE 'node-collector-%' "
                    f"SINCE {since} UNTIL {until}", creds)
        if rows and rows[0].get('p'):
            return rows[0]['p']
    sys.exit('No node-collector pod found on the host, use --pod')


# --- Runner --------------------------------------------------------------------------------------------------------

def load(directory, page):
    path = os.path.join(HERE, directory, page + '.json')
    if not os.path.exists(path):
        return {}
    with open(path) as f:
        data = json.load(f)
    return {t['id']: t for t in data} if isinstance(data, list) else data


def diff_percent(a, b):
    return 0.0 if a == b else abs(a - b) / max(abs(a), abs(b)) * 100


def main():
    env = os.environ.get
    p = argparse.ArgumentParser(description='Run the metrics tests against New Relic, VictoriaMetrics or both')
    p.add_argument('--backend', default='compare', choices=['newrelic', 'victoria-metrics', 'compare'])
    p.add_argument('--page', help='comma separated pages, default all, e.g. host_system')
    p.add_argument('--test', help='only this test ID')
    p.add_argument('--cluster', default=env('CLUSTER_NAME', 'voters'))
    p.add_argument('--host', default=env('HOST_NAME', 'ip-10-0-5-11.eu-west-1.compute.internal'))
    p.add_argument('--namespace', default=env('OTEL_NAMESPACE', 'otel'))
    p.add_argument('--pod', default=env('POD_NAME'), help='default the node-collector pod on the host, its name changes when it\'s replaced')
    p.add_argument('--container', default=env('CONTAINER_NAME', 'otc-container'))
    p.add_argument('--net-if', default=env('NET_IF', 'ens5'))
    p.add_argument('--mount-point', default=env('MOUNT_POINT', '/'))
    p.add_argument('--disk-device', default=env('DISK_DEVICE', ''),
                   help='regexp of disk devices to sum for the host counter comparison, matching the collector diskDevices, e.g. vda$; all devices when empty')
    p.add_argument('--disk-mount-point', default=env('DISK_MOUNT_POINT', '/sysroot'),
                   help='system.disk.io\'s mountpoint in New Relic, set by otel-node')
    p.add_argument('--process-pid', default=env('PROCESS_PID'),
                   help='the process for the process tests, default the busiest by CPU, disk reads, disk writes, open file descriptors and threads')
    p.add_argument('--window', type=int, default=int(env('WINDOW_MINUTES', '10')), help='minutes')
    p.add_argument('--lag', type=int, default=int(env('LAG_MINUTES', '3')), help='minutes, the window ends this long ago')
    p.add_argument('--vm-url', default=env('VM_URL'))
    p.add_argument('--ca', default=env('VM_CA'))
    p.add_argument('--tolerance', type=float, default=5, help='percent, unless the test sets its own')
    p.add_argument('--validate-host', action='store_true', help='compare with values measured in the debug pod')
    p.add_argument('--debug-pod', default=env('DEBUG_POD', 'host-debug'))
    p.add_argument('--debug-namespace', default=env('DEBUG_NAMESPACE', 'host-debug'))
    p.add_argument('--verbose', action='store_true')
    p.add_argument('--fail-fast', action='store_true')
    args = p.parse_args()
    use_nr = args.backend in ('newrelic', 'compare')
    use_vm = args.backend in ('victoria-metrics', 'compare')
    if use_vm and not args.vm_url:
        p.error('--vm-url or VM_URL is required for VictoriaMetrics')

    pages = args.page.split(',') if args.page else sorted(
        os.path.basename(f)[:-5] for f in glob.glob(os.path.join(HERE, 'newrelic', '*.json')))
    creds = nr_credentials() if use_nr else None
    context = ssl.create_default_context(cafile=args.ca) if args.ca else None
    # New Relic's newest deltas and golden metrics arrive a couple of minutes late
    until = (int(time.time()) - args.lag * 60) * 1000
    since = until - args.window * 60000
    at = (until - 1) / 1000  # VictoriaMetrics' window excludes its start, NRQL's excludes UNTIL
    window = f'{args.window}m'

    if not args.pod:
        args.pod = default_pod(args, creds, since, until, use_nr)
    values = {'cluster': args.cluster, 'host': args.host, 'label': args.host, 'namespace': args.namespace,
              'pod': args.pod, 'container': args.container, 'net_if': args.net_if, 'mount_point': args.mount_point,
              'disk_mount_point': args.disk_mount_point,
              'cpu_max': 100, 'memory_max': 100, 'storage_max': 100, 'cpu_throttling_max': 100}

    # The process tests use the host's busiest process for each section of the page, as the New Relic shell tests did
    for prefix, metric, where in (('', 'process.cpu.utilization', ''), ('read_', 'process.disk.io', " AND direction = 'read'"),
                                  ('write_', 'process.disk.io', " AND direction = 'write'"),
                                  ('fd_', 'process.open_file_descriptors', ''), ('threads_', 'process.threads', '')):
        pid, name = args.process_pid, ''
        if use_nr:
            if pid:
                rows = nrql(f"SELECT latest(process.executable.name) AS n FROM Metric WHERE host.name = '{args.host}' "
                            f"AND process.pid = {pid} SINCE {since} UNTIL {until}", creds)
                name = rows[0].get('n') or '' if rows else ''
            else:
                rows = nrql(f"SELECT average({metric}) AS v FROM Metric WHERE metricName = '{metric}' AND host.name = '{args.host}'"
                            f"{where} FACET process.pid, process.executable.name LIMIT 1 SINCE {since} UNTIL {until}", creds)
                pid, name = rows[0]['facet'] if rows else ('0', '')
        values[prefix + 'process_pid'], values[prefix + 'process_name'] = pid or '0', name
        values[prefix + 'process_filter'] = f"process.pid = {pid or 0}"
    vm_values = dict(values, window=window, __interval=window, __range=window, __rate_interval=window)

    facts = host_values(args, values) if args.validate_host else None
    guids, failures, total = {}, 0, 0
    print(f"Window {time.strftime('%H:%M', time.gmtime(since / 1000))} to {time.strftime('%H:%M', time.gmtime(until / 1000))} UTC, "
          f"cluster {args.cluster}, host {args.host}, pod {args.namespace}/{args.pod}, container {args.container}, "
          f"processes " + ', '.join(f"{values[p + 'process_pid']} {values[p + 'process_name']}" for p in ('', 'read_', 'write_', 'fd_', 'threads_')))
    for page in pages:
        nr_tests, vm_tests, host_specs = load('newrelic', page), load('victoria-metrics', page), load('host', page)
        entity = PAGE_ENTITY.get(page, 'host')
        if use_nr and entity and entity not in guids:
            rows = nrql(ENTITY_QUERY[entity].format(**values) + f' SINCE {since} UNTIL {until}', creds)
            found = (rows[0].get('uniques.entity.guid') or []) if rows else []
            guids[entity] = found[0] if found else 'not-found'
        values['guid'] = guids.get(entity, '')
        print(f'\n{page}' + (f" ({entity} {values['guid']})" if use_nr and entity else ''))
        for test_id, test in nr_tests.items():
            if args.test and test_id != args.test:
                continue
            total += 1
            test['resolved_args'] = [a.format(**values) for a in test['args']]
            field = field_of(test)
            line, ok = [], True
            nr_val = vm_val = None
            if use_nr:
                try:
                    rows = nrql(test['nrql'].format(**values) + f' SINCE {since} UNTIL {until}', creds)
                    nr_val = nr_value(rows, field)
                    passed, msg = check(test, nr_val, rows)
                    ok &= bool(passed)
                    line.append(f"NR {'ok' if passed else 'FAIL'} {msg}")
                except Exception as e:
                    ok = False
                    line.append(f'NR ERROR {e}')
            vm_test = vm_tests.get(test_id)
            if use_vm:
                if not vm_test:
                    line.append('VM missing')
                    ok = False
                elif vm_test.get('unsupported'):
                    line.append(f"VM n/a: {vm_test['unsupported']}")
                else:
                    try:
                        exprs = vm_test['metricsql']
                        exprs = exprs if isinstance(exprs, dict) else {field or 'value': exprs}
                        results = {name: metricsql(vm_substitute(e, vm_values), args.vm_url, at, context) for name, e in exprs.items()}
                        first = results.get(field) or next(iter(results.values()))
                        vm_val = first[0][1] if first else None
                        passed, msg = check(test, vm_val, [r for r in first])
                        ok &= bool(passed)
                        line.append(f"VM {'ok' if passed else 'FAIL'} {msg}")
                        if args.backend == 'compare' and numeric(nr_val) and numeric(vm_val):
                            tol = vm_test.get('tolerance', args.tolerance)
                            d = diff_percent(nr_val, vm_val)
                            if d > tol:
                                ok = False
                                line.append(f'DIFF {d:.1f}% > {tol:g}%')
                            else:
                                line.append(f'match {d:.1f}%')
                    except Exception as e:
                        ok = False
                        line.append(f'VM ERROR {e}')
            if facts is not None and test_id in host_specs:
                spec = host_specs[test_id]
                spec = spec if isinstance(spec, dict) else {'value': spec}
                hv, tol = host_value(spec, facts), spec.get('tolerance', 10)
                ref, what = (vm_val, 'VM') if numeric(vm_val) else (nr_val, 'NR')
                if spec.get('vm_counter'):
                    # The host's counter total against VictoriaMetrics' raw counter, at the time the host was measured
                    ref, what = None, 'VM counter'
                    if use_vm:
                        try:
                            sel = vm_substitute(spec['vm_counter'], vm_values)
                            r = metricsql(f'sum(last_over_time({sel}[2m]) + rate({sel}[5m]) * ({facts["time"]:.3f} - tlast_over_time({sel}[2m])))',
                                          args.vm_url, facts['time'], context)
                            ref = r[0][1] if r else None
                        except Exception as e:
                            ok = False
                            line.append(f'VM counter ERROR {e}')
                if hv is None or not numeric(ref):
                    line.append(f'host {hv!r}' + (' (needs VictoriaMetrics)' if spec.get('vm_counter') and not use_vm else ''))
                else:
                    d = diff_percent(hv, ref)
                    if d > tol and spec.get('known_difference'):
                        # Reported, but not a failure, e.g. a deliberate difference in the New Relic pipeline
                        line.append(f"host {hv:.6g} vs {what} {ref:.6g} known difference {d:.1f}%: {spec['known_difference']}")
                    else:
                        line.append(f'host {hv:.6g} vs {what} {ref:.6g} ' + ('match' if d <= tol else f'DIFF {d:.1f}% > {tol:g}%'))
                        ok &= d <= tol
            if not ok and test.get('optional') and not numeric(nr_val) and not numeric(vm_val):
                ok = True
                line.append(f"optional, {test['optional']}")
            if not ok:
                failures += 1
            if args.verbose or not ok:
                print(f"  {'PASS' if ok else 'FAIL'} {test_id}: {test['title']}: " + ', '.join(line))
            if args.fail_fast and not ok:
                break
        else:
            continue
        break
    print(f'\n{total - failures} of {total} tests passed')
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
