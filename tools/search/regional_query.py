#!/usr/bin/env python3
"""Regional query with explicit alternative-target branches.

Runs the primary compiled OpenCC table through the formal `search text`
command, then adds bounded branches for dropped multi-target entries whose
source occurs in the input query. Every result records its conversion basis
and original row bytes; merged rows deduplicate by the declared source key.
"""
import argparse, json, subprocess, sys
from pathlib import Path

ap = argparse.ArgumentParser()
ap.add_argument('--exe', required=True)
ap.add_argument('--bundle', required=True)
ap.add_argument('--table', default='docs')
ap.add_argument('--column', default='body')
ap.add_argument('--key', default='id')
ap.add_argument('--query', required=True)
ap.add_argument('--dict', required=True, help='compiled regional TSV used by search text')
ap.add_argument('--transform', default='s2twp')
ap.add_argument('--opencc-dicts', required=True, help='raw OpenCC dictionary directory')
ap.add_argument('--top', type=int, default=10)
ap.add_argument('--all-terms', action='store_true')
ap.add_argument('--max-branches', type=int, default=8)
ap.add_argument('--max-recorded', type=int, default=16)
a = ap.parse_args()
if a.top <= 0 or a.max_branches < 0 or a.max_recorded < 0:
    sys.exit('top/max-branches/max-recorded must be non-negative with top positive')
rawdir = Path(a.opencc_dicts)
if not rawdir.is_dir():
    sys.exit('opencc dictionary directory missing or not a directory: ' + str(rawdir))
required_raw = ['STPhrases.txt', 'STCharacters.txt', 'TWPhrases.txt', 'TWVariantsPhrases.txt',
                'TWVariants.txt', 'HKVariantsPhrases.txt', 'HKVariants.txt']
missing_raw = [name for name in required_raw if not (rawdir / name).is_file()]
if missing_raw:
    sys.exit('opencc dictionary resource incomplete: missing ' + ', '.join(missing_raw))


def search(query):
    cmd = [a.exe, 'search', 'text', a.bundle, '--table', a.table, '--column', a.column,
           '--query', query, '--rank', 'bm25', '--top', str(a.top), '--transform', a.transform,
           '--dict', a.dict]
    if a.all_terms:
        cmd += ['--all-terms']
    p = subprocess.run(cmd, capture_output=True)
    if p.returncode != 0:
        sys.stderr.buffer.write(p.stderr)
        sys.exit('search branch failed: ' + query)
    return json.loads(p.stdout.decode('utf8')).get('results', [])


def rows_for(results):
    out = []
    for r in results:
        row = r.get('row') or {}
        if a.key not in row or row.get(a.key) is None:
            sys.exit('declared key column is missing or NULL in source result: ' + a.key)
        out.append(dict(key=row.get(a.key), text=row.get(a.column), score=r.get('score'),
                        row=row, source=r.get('source')))
    return out


def quote_sql_ident(name):
    return '"' + name.replace('"', '""') + '"'


# Validate the declared key against the schema even when no query row matches.
probe = subprocess.run([a.exe, 'sql', a.bundle,
                        f'SELECT {quote_sql_ident(a.key)} FROM {quote_sql_ident(a.table)} LIMIT 0'],
                       capture_output=True)
if probe.returncode != 0:
    sys.stderr.buffer.write(probe.stderr)
    sys.exit('declared key column is missing or invalid in source schema: ' + a.key)

primary_rows = rows_for(search(a.query))
# Collect dropped alternatives from raw OpenCC dictionaries, in deterministic
# file/line order. Only entries matching the input query are branched.
branches = {}
recorded = 0
for fname in required_raw:
    path = rawdir / fname
    for no, line in enumerate(path.read_text('utf8').splitlines(), 1):
        if not line or line.startswith('#') or '\t' not in line:
            continue
        src, vals = line.split('\t', 1)
        targets = vals.split()
        if len(targets) < 2 or src not in a.query:
            continue
        for alt in targets[1:]:
            q2 = a.query.replace(src, alt)
            if q2 == a.query or q2 in branches:
                continue
            record = dict(source=src, preferred=targets[0], alternative=alt,
                          dictionary=fname, line=no, equivalent_query=q2)
            recorded += 1
            if a.max_recorded and recorded > a.max_recorded:
                continue
            if len(branches) >= a.max_branches:
                continue
            rows = rows_for(search(q2))
            record['results'] = rows
            branches[q2] = record

merged = {}
for r in primary_rows:
    k = str(r['key'])
    merged[k] = dict(key=r['key'], text=r['text'], score=r['score'], row=r['row'], source=r['source'],
                     matched_branches=[dict(query=a.query, reason='primary_preferred_target',
                                            dictionary=None, source=None, alternative=None)],
                     primary=True)
for q2, b in branches.items():
    for r in b['results']:
        k = str(r['key'])
        branch_info = dict(query=q2, reason='alternative_target', dictionary=b['dictionary'],
                           source=b['source'], preferred=b['preferred'], alternative=b['alternative'])
        if k not in merged:
            merged[k] = dict(key=r['key'], text=r['text'], score=r['score'], row=r['row'], source=r['source'],
                             matched_branches=[branch_info], primary=False)
        elif not any(x['alternative'] == b['alternative'] and x['source'] == b['source'] for x in merged[k]['matched_branches']):
            merged[k]['matched_branches'].append(branch_info)

out = dict(contract='holo.regional.branches.v1', query=a.query, transform=a.transform,
           dict=a.dict, key=a.key, column=a.column, table=a.table,
           primary=dict(query=a.query, results=primary_rows),
           alternatives=[branches[q] for q in branches],
           truncated_alternatives=(recorded > len(branches)),
           merged=list(merged.values()), total_merged=len(merged))
sys.stdout.write(json.dumps(out, ensure_ascii=False, separators=(',', ':')) + '\n')
