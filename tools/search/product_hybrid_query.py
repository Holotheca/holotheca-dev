#!/usr/bin/env python3
"""Product query adapter: optional real semantic channel + native lexical BM25.

`--channel lexical` is an independent native path: it never imports/executes
the offline model and works when the optional resources are absent. Semantic
and hybrid modes require the removable offline ONNX capability. Hybrid RRF is
recomputed from the actual per-row ranks of both channels.
"""
import argparse, json, math, subprocess, sys
from pathlib import Path

ap = argparse.ArgumentParser()
ap.add_argument('--resources', required=True)
ap.add_argument('--exe', required=True)
ap.add_argument('--index', required=True)
ap.add_argument('--query', required=True)
ap.add_argument('--bundle', required=True)
ap.add_argument('--table', default='docs')
ap.add_argument('--column', default='body')
ap.add_argument('--key', default='id')
ap.add_argument('--channel', choices=['semantic', 'lexical', 'hybrid'], default='hybrid')
ap.add_argument('--top', type=int, default=10)
ap.add_argument('--candidate-depth', type=int, default=100)
ap.add_argument('--k', type=int, default=60)
ap.add_argument('--plugin-lock')
a = ap.parse_args()
if a.top <= 0 or a.candidate_depth <= 0 or a.k <= 0:
    sys.exit('top, candidate-depth and k must be positive')
script = Path(__file__).resolve().parent / 'query_semantic_offline.py'


def emit_error(msg, err=b''):
    if err:
        sys.stderr.buffer.write(err if isinstance(err, bytes) else str(err).encode())
    sys.stderr.write(str(msg).rstrip() + '\n')
    sys.exit(1)


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(',', ':')) + '\n')
    sys.exit(0)


def lexical_channel():
    cmd = [a.exe, 'search', 'text', a.bundle, '--table', a.table, '--column', a.column,
           '--query', a.query, '--rank', 'bm25', '--top', str(a.candidate_depth), '--evidence']
    proc = subprocess.run(cmd, capture_output=True)
    if proc.returncode != 0:
        emit_error('lexical channel failed; no hybrid fallback', proc.stderr)
    try:
        lex = json.loads(proc.stdout.decode('utf8'))
    except Exception as exc:
        emit_error('lexical channel emitted invalid JSON: ' + str(exc))
    out = {}
    for pos, r in enumerate(lex.get('results') or [], 1):
        row = r.get('row')
        if not isinstance(row, dict) or a.key not in row:
            emit_error('lexical result lacks declared key column ' + a.key)
        rk = row[a.key]
        score = r.get('score') or {}
        rank = score.get('rank', pos)
        value = score.get('value')
        if rank != pos or not isinstance(value, (int, float)) or isinstance(value, bool) or not math.isfinite(value):
            emit_error('lexical result has invalid BM25 rank/score')
        if str(rk) in out:
            emit_error('ambiguous declared key column ' + a.key + ': duplicate key ' + str(rk) + ' cannot identify result rows')
        ev = r.get('evidence') or {}
        out[str(rk)] = dict(row_key=rk, rank=rank, bm25=value,
                            rrf_contribution=1.0 / (a.k + rank),
                            source=r.get('source'),
                            evidence=dict(table=ev.get('table'), row_index=ev.get('row_index'),
                                          primary_key=ev.get('primary_key'), matched_ranges=ev.get('matched_ranges'),
                                          integrity=ev.get('integrity')),
                            text=row.get(a.column))
    rows = sorted(out.values(), key=lambda x: x['rank'])
    return rows[:a.top], out


# Pure lexical channel never starts Python model loading, tokenizer or ONNX.
if a.channel == 'lexical':
    shown, _ = lexical_channel()
    emit(dict(contract='holo.product.lexical.v1', backend='native-bm25',
              query=a.query, table=a.table, column=a.column, key=a.key,
              results=shown, returned=len(shown), rrf=None))

# Optional offline encoder + checked plugin-enabled/native semantic command.
sem_cmd = [sys.executable, '-I', '-B', '-X', 'utf8', str(script), '--resources', a.resources,
           '--exe', a.exe, '--index', a.index, '--query', a.query, '--channel', 'semantic',
           '--top', str(a.candidate_depth), '--bundle', a.bundle, '--table', a.table,
           '--column', a.column, '--key', a.key]
if a.plugin_lock:
    sem_cmd += ['--plugin-lock', a.plugin_lock]
sem_proc = subprocess.run(sem_cmd, capture_output=True)
if sem_proc.returncode != 0:
    emit_error('semantic channel failed; no hybrid fallback', sem_proc.stderr)
try:
    sem = json.loads(sem_proc.stdout.decode('utf8'))
except Exception as exc:
    emit_error('semantic channel emitted invalid JSON: ' + str(exc))
if sem.get('provenance') != 'source-bundle-verified':
    emit_error('semantic channel provenance is not source-bundle-verified; refusing result')
sem_results = sem.get('results') or []
by_row = {}
for pos, r in enumerate(sem_results, 1):
    if not isinstance(r, dict) or 'row_key' not in r:
        emit_error('malformed semantic result row')
    ch = (r.get('channels') or {}).get('semantic')
    if not isinstance(ch, dict):
        emit_error('semantic result row has no semantic evidence channel')
    rk = r['row_key']
    if str(rk) in by_row:
        emit_error('duplicate semantic row key in channel result')
    if ch.get('rank') != pos:
        emit_error('semantic channel rank is not contiguous 1..N')
    by_row[str(rk)] = dict(row_key=rk, rank=pos, channel=ch,
                           contribution=1.0 / (a.k + pos))

if a.channel == 'semantic':
    out = dict(sem)
    out['contract'] = 'holo.product.semantic.v1'
    out['backend'] = 'offline-onnx+semantic'
    out['candidate_depth'] = a.candidate_depth
    out['total_candidates'] = len(sem_results)
    out['results'] = sem_results[:a.top]
    out['returned'] = len(out['results'])
    out['rrf'] = None
    emit(out)

# Hybrid uses the same native lexical channel but only returns the top window.
_, lex_map = lexical_channel()
fused = []
for key in set(by_row) | set(lex_map):
    s = by_row.get(key)
    l = lex_map.get(key)
    rrf = (s['contribution'] if s else 0.0) + (l['rrf_contribution'] if l else 0.0)
    row_key = s['row_key'] if s else l['row_key']
    channels = {}
    if s:
        channels['semantic'] = dict(s['channel'], rank=s['rank'], rrf_contribution=s['contribution'])
    else:
        channels['semantic'] = None
    if l:
        channels['lexical'] = dict(rank=l['rank'], bm25=l['bm25'], rrf_contribution=l['rrf_contribution'],
                                   evidence=l['evidence'], source=l['source'], text=l['text'])
    else:
        channels['lexical'] = None
    tie = (0, row_key) if isinstance(row_key, int) and not isinstance(row_key, bool) else (1, str(row_key))
    fused.append((rrf, s['rank'] if s else 1 << 30, l['rank'] if l else 1 << 30, tie, row_key, channels))
fused.sort(key=lambda x: (-x[0], x[1], x[2], x[3]))
results = []
for rrf, _, _, _, row_key, channels in fused[:a.top]:
    results.append(dict(row_key=row_key, rrf=rrf, channels=channels, reason='rrf_fusion'))
emit(dict(contract='holo.product.hybrid.v1', backend='native-bm25+semantic',
          query=a.query, k=a.k, candidate_depth=a.candidate_depth,
          provenance=sem.get('provenance'), semantic=dict(model=sem.get('model'), plugin=sem.get('plugin')),
          results=results, returned=len(results), total_candidates=len(fused)))
