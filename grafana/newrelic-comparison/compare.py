#!/usr/bin/env python3
"""Compare the New Relic comparison dashboards' NRQL and MetricsQL results, see README.md.

Runs each panel's NRQL in New Relic and its MetricsQL in VictoriaMetrics over the same window, the 10 minutes to a
minute ago by default, and prints the results that differ by more than the tolerance.

Usage: compare.py --cluster <cluster> [--host <node>] [--vm-url <url>] [--ca <CA file>] [--window 10] [--tolerance 5]
                  [--dashboard <file>] [--verbose]

The New Relic User API key and account ID are read from NEW_RELIC_API_KEY and NEW_RELIC_ACCOUNT_ID, or from the
newrelic CLI's credentials file, NEW_RELIC_CREDENTIALS, default ../../data/.newrelic/credentials.json, which isn't in
git. NEW_RELIC_REGION is eu or us, default eu. --vm-url defaults to VM_URL, e.g.
https://victoria-metrics.<ingress domain>, or http://localhost:8428 with a port forward to vmsingle.
"""

import argparse
import json
import os
import re
import ssl
import sys
import time
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from panels import DASHBOARDS, is_rate, nrql_text  # noqa: E402

NERDGRAPH = {'eu': 'https://api.eu.newrelic.com/graphql', 'us': 'https://api.newrelic.com/graphql'}


def nr_credentials():
    key, account = os.environ.get('NEW_RELIC_API_KEY'), os.environ.get('NEW_RELIC_ACCOUNT_ID')
    region = os.environ.get('NEW_RELIC_REGION', 'eu')
    if not key or not account:
        path = os.environ.get('NEW_RELIC_CREDENTIALS', os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                                    '../../data/.newrelic/credentials.json'))
        with open(path) as f:
            profile = json.load(f)['default']
        key, account, region = profile['apiKey'], profile['accountID'], profile.get('region', region)
    return key, int(account), region.lower()


def nrql(query, creds):
    key, account, region = creds
    body = json.dumps({'query': 'query($a:Int!,$q:Nrql!){actor{account(id:$a){nrql(query:$q, timeout:60){results}}}}',
                       'variables': {'a': account, 'q': query}}).encode()
    req = urllib.request.Request(NERDGRAPH[region], body, {'API-Key': key, 'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=90) as resp:
        data = json.load(resp)
    if data.get('errors'):
        raise RuntimeError(data['errors'][0].get('message'))
    return data['data']['actor']['account']['nrql']['results']


def metricsql(query, url, at, context):
    params = urllib.parse.urlencode({'query': query, 'time': at})
    with urllib.request.urlopen(f'{url}/api/v1/query?{params}', timeout=60, context=context) as resp:
        data = json.load(resp)
    if data.get('status') != 'success':
        raise RuntimeError(data.get('error'))
    return [(r['metric'], float(r['value'][1])) for r in data['data']['result']]


def nr_values(rows, facets, aliases):
    """{(facet values): {alias: value}} from NRQL results, a single unaliased value is stored under None."""
    out = {}
    for row in rows:
        if facets:
            facet = row.get('facet')
            key = tuple(facet) if isinstance(facet, list) else (facet,)
        else:
            key = ()
        values = {}
        for name, value in row.items():
            if name == 'facet' or name in [f for f, _ in facets] or not isinstance(value, (int, float)):
                continue
            values[name if name in aliases else None] = float(value)
        out[key] = values
    return out


def substitute(expr, args, window):
    for var, value in (('$__rate_interval', window), ('$__interval', window), ('$__range', window),
                       ('$cluster', args.cluster), ('$host', args.host or ''), ('$namespace', '.*')):
        expr = expr.replace(var, value)
    return expr


def main():
    parser = argparse.ArgumentParser(description='Compare the New Relic comparison dashboards\' NRQL and MetricsQL')
    parser.add_argument('--cluster', required=True)
    parser.add_argument('--host', help='node for the host summary dashboard, by default it is skipped')
    parser.add_argument('--vm-url', default=os.environ.get('VM_URL'))
    parser.add_argument('--ca', help='CA certificate file for the VictoriaMetrics URL')
    parser.add_argument('--window', type=int, default=10, help='minutes')
    parser.add_argument('--tolerance', type=float, default=5, help='percent')
    parser.add_argument('--rate-tolerance', type=float, default=10, help='percent, for rates of counters')
    parser.add_argument('--dashboard', help='only this dashboard, its file name, e.g. nr-host-summary')
    parser.add_argument('--verbose', action='store_true', help='print every result, not only the differences')
    args = parser.parse_args()
    if not args.vm_url:
        parser.error('--vm-url or VM_URL is required')

    creds = nr_credentials()
    context = ssl.create_default_context(cafile=args.ca) if args.ca else None
    window = f'{args.window}m'
    # The same window in both, New Relic's includes SINCE and excludes UNTIL, VictoriaMetrics' window excludes its start
    # and includes the query time, so the query time is a millisecond before UNTIL
    until = (int(time.time()) - 60) * 1000
    since = f' SINCE {until - args.window * 60000} UNTIL {until}'
    at = (until - 1) / 1000
    failures = 0
    for dashboard in DASHBOARDS:
        if args.dashboard and dashboard['file'] != args.dashboard:
            continue
        if 'host' in dashboard['variables'] and not args.host:
            print(f"Skipping {dashboard['title']}, use --host")
            continue
        print(f"\n{dashboard['title']}")
        for _, panels in dashboard['rows']:
            for panel in panels:
                facets = panel.get('facets', [])
                aliases = [legend for legend, _ in panel['targets']]
                query = re.sub(r'\s+TIMESERIES\b.*$', '', nrql_text(panel, cluster=args.cluster, host=args.host))
                try:
                    nr = nr_values(nrql(query + since, creds), facets, aliases)
                except Exception as e:
                    print(f"  ERROR {panel['title']}: NRQL: {e}")
                    failures += 1
                    continue
                tolerance = args.rate_tolerance if is_rate(panel) else args.tolerance
                limited = 'LIMIT 10' in query or 'topk' in panel['targets'][0][1]
                for legend, expr in panel['targets']:
                    alias = legend if any(legend in v for v in nr.values()) else None
                    try:
                        vm = metricsql(substitute(expr, args, window), args.vm_url, at, context)
                    except Exception as e:
                        print(f"  ERROR {panel['title']} {legend}: MetricsQL: {e}")
                        failures += 1
                        continue
                    vm_values = {tuple(m.get(label, '') for _, label in facets): v for m, v in vm}
                    nr_target = {k: v[alias] for k, v in nr.items() if alias in v}
                    keys = set(nr_target) | set(vm_values)
                    if limited:
                        keys = set(nr_target) & set(vm_values)
                    diffs = []
                    for key in sorted(keys, key=str):
                        a, b = nr_target.get(key), vm_values.get(key)
                        if a is None or b is None:
                            # Missing on one side counts as zero, e.g. a count of 0 or a series with no data
                            a, b = a or 0.0, b or 0.0
                        diff = 0.0 if a == b else abs(a - b) / max(abs(a), abs(b)) * 100
                        diffs.append((diff, key, a, b))
                    bad = [d for d in diffs if d[0] > tolerance]
                    # No results in either, e.g. no restarted containers, is a match
                    status = 'DIFF' if bad else 'OK  '
                    if bad:
                        failures += 1
                    name = panel['title'] + (f' / {legend}' if len(panel['targets']) > 1 else '')
                    if not diffs:
                        print(f"  {status} {name}: no results in either")
                        continue
                    print(f"  {status} {name}: {len(diffs)} results, {len(bad)} differ by more than {tolerance:g}%")
                    for diff, key, a, b in (diffs if args.verbose else bad[:5]):
                        print(f"         {'/'.join(map(str, key)) or 'value'}: New Relic {a:.4g}, VictoriaMetrics {b:.4g} ({diff:.1f}%)")
    print(f"\n{failures} panel queries differ or failed")
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
