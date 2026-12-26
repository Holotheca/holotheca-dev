#!/usr/bin/env python3
"""Encode a query with the fixed offline ONNX model and call the Holotheca CLI semantic search."""
import argparse, hashlib, json, os, subprocess, sys
from pathlib import Path
ap = argparse.ArgumentParser()
ap.add_argument('--resources', required=True); ap.add_argument('--exe', required=True)
ap.add_argument('--index', required=True); ap.add_argument('--query', required=True)
ap.add_argument('--top', type=int, default=5); ap.add_argument('--channel', default='semantic')
ap.add_argument('--bundle'); ap.add_argument('--table', default='docs'); ap.add_argument('--column', default='body'); ap.add_argument('--key', default='id')
ap.add_argument('--plugin-lock')
a = ap.parse_args(); res = Path(a.resources).resolve(); sys.path.insert(0, str(res / 'offline'))
os.environ.update(HF_HUB_OFFLINE='1', TOKENIZERS_PARALLELISM='false')
import onnxruntime as rt, numpy as np
rt.disable_telemetry_events(); from tokenizers import Tokenizer
assert (rt.__version__, np.__version__) == ('1.20.1', '2.2.6')
cfg = json.loads((res / 'model-config.json').read_text('utf8'))
if cfg.get('model_sha256') and hashlib.sha256((res / 'model/Xenova/onnx/model.onnx').read_bytes()).hexdigest() != cfg['model_sha256']: raise SystemExit('model.onnx SHA-256 does not match model-config.json; refusing query')
if cfg.get('tokenizer_sha256') and hashlib.sha256((res / 'model/BAAI/tokenizer.json').read_bytes()).hexdigest() != cfg['tokenizer_sha256']: raise SystemExit('tokenizer.json SHA-256 does not match model-config.json; refusing query')
if cfg.get('pooling') != 'CLS' or cfg.get('normalize') != 'L2' or cfg.get('max_length') != 512 or cfg.get('dimension') != 512: raise SystemExit('unsupported model config pooling/normalize/max_length/dimension')
idx_preview = json.loads(Path(a.index).read_text('utf8'))
im = idx_preview.get('model') if isinstance(idx_preview, dict) else None
if not isinstance(im, dict) or im.get('id') != cfg.get('model_id') or im.get('revision') != cfg.get('revision') or im.get('dim') != cfg.get('dimension'):
    raise SystemExit('semantic index model mismatch (id/revision/dim does not match fixed local model config); rebuild index')
source_binding = idx_preview.get('source') if isinstance(idx_preview, dict) else None
if a.bundle:
    if not isinstance(source_binding, dict):
        raise SystemExit('semantic index has no source bundle/table/column/key binding; cannot verify provenance; rebuild index')
    actual_bundle_sha = hashlib.sha256(Path(a.bundle).read_bytes()).hexdigest()
    if actual_bundle_sha != source_binding.get('bundle_sha256'):
        raise SystemExit('source bundle version does not match the version bound into the semantic index; refusing result')
    if (a.table, a.column, a.key) != (source_binding.get('table'), source_binding.get('column'), source_binding.get('key')):
        raise SystemExit('source table/column/key does not match the semantic index binding; refusing result')
tok = Tokenizer.from_file(str(res / 'model/BAAI/tokenizer.json')); tok.no_truncation()
enc = tok.encode(cfg['query_prefix'] + a.query)
if len(enc.ids) > 512: raise SystemExit(f'query exceeds 512 tokens ({len(enc.ids)})')
opt = rt.SessionOptions(); opt.intra_op_num_threads = 2; opt.inter_op_num_threads = 1
sess = rt.InferenceSession(str(res / 'model/Xenova/onnx/model.onnx'), sess_options=opt, providers=['CPUExecutionProvider'])
feed = {}
for name, attr in [('input_ids', 'ids'), ('attention_mask', 'attention_mask'), ('token_type_ids', 'type_ids')]:
    feed[name] = np.asarray([getattr(enc, attr)], dtype=np.int64)
v = sess.run(['last_hidden_state'], feed)[0][:, 0, :]
if v.shape != (1, 512) or not np.isfinite(v).all(): raise SystemExit('invalid model output')
n = np.linalg.norm(v, axis=1, keepdims=True)
if not np.all(n > 0): raise SystemExit('zero query vector')
v = v / n
qv = ','.join(format(float(x), '.9g') for x in v[0])
search_cmd = [a.exe, 'search', 'semantic', a.index, '--query-vector', qv, '--channel', a.channel, '--top', str(a.top)]
if a.plugin_lock:
    search_cmd += ['--plugin-lock', a.plugin_lock]
p = subprocess.run(search_cmd, capture_output=True)
if p.returncode != 0: sys.stderr.write(p.stderr.decode('utf8', 'replace')); sys.exit(p.returncode)
out = p.stdout.decode('utf8'); result_obj = json.loads(out)
if a.bundle:
    sql = f'SELECT "{a.key}" AS row_key, "{a.column}" AS body FROM "{a.table}" ORDER BY "{a.key}"'
    z = subprocess.run([a.exe, 'sql', a.bundle, sql], capture_output=True)
    if z.returncode != 0: sys.stderr.write(z.stderr.decode('utf8', 'replace')); sys.exit(z.returncode)
    rows = {str(r['row_key']): r.get('body') for r in json.loads(z.stdout.decode('utf8'))}
    # Index-side identity for every channel: bind the returned channel to its
    # stored segment, including textual segment coordinates, not just text.
    indexed = {}
    for sg in idx_preview.get('segments', []):
        if isinstance(sg, dict):
            indexed.setdefault(str(sg.get('row_key')), []).append(sg)
    verified_channels = 0
    for r in result_obj.get('results', []):
        source = rows.get(str(r.get('row_key')))
        if not isinstance(source, str): sys.exit('source row_key missing from source bundle/table/column; refusing result')
        channels = r.get('channels')
        if not isinstance(channels, dict) or not channels:
            sys.exit('result has no evidence channels to verify; refusing source verification')
        for cname, ch in channels.items():
            unknown = set(channels) - {'semantic', 'lexical'}
            if unknown:
                sys.exit('result contains an unrecognized evidence channel; refusing source verification')
            if ch is None: continue
            if cname not in ('semantic', 'lexical') or not isinstance(ch, dict):
                sys.exit('malformed evidence channel; refusing source verification')
            os_, oe = ch.get('original_byte_start'), ch.get('original_byte_end')
            if not isinstance(os_, int) or isinstance(os_, bool) or not isinstance(oe, int) or isinstance(oe, bool) or os_ < 0 or oe < os_:
                sys.exit('original byte range invalid against source; refusing result')
            try: actual = source.encode('utf8')[os_:oe].decode('utf8')
            except Exception: sys.exit('original byte range invalid against source; refusing result')
            if actual != ch.get('text'): sys.exit('original byte range/text mismatch against source; refusing result')
            matched = False
            for sg in indexed.get(str(r.get('row_key')), []):
                if (sg.get('segment_index') == ch.get('segment_index') and
                    sg.get('text') == ch.get('text') and
                    sg.get('original_byte_start') == ch.get('original_byte_start') and
                    sg.get('original_byte_end') == ch.get('original_byte_end') and
                    sg.get('byte_start') == ch.get('segment_byte_start') and
                    sg.get('byte_end') == ch.get('segment_byte_end')):
                    if cname == 'lexical':
                        lr = sg.get('lexical_rank')
                        if not isinstance(lr, int) or isinstance(lr, bool) or lr <= 0: continue
                    matched = True
                    break
            if not matched:
                sys.exit('evidence channel is not backed by the indexed segment/text channel; refusing source verification')
            verified_channels += 1
    if verified_channels == 0:
        sys.exit('no returned evidence channel could be verified against the source; refusing verification')
    result_obj['provenance'] = 'source-bundle-verified'
    result_obj['provenance_detail'] = {'source_bundle_sha256': source_binding['bundle_sha256'], 'verified_channels': verified_channels}
else:
    result_obj['provenance'] = 'index-supplied-unverified'
sys.stdout.write(json.dumps(result_obj, ensure_ascii=False, separators=(',', ':')) + '\n')
sys.exit(0)
