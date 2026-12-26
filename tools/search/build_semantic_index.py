#!/usr/bin/env python3
"""Explicit offline semantic index builder (CPU, local files).

Reads rows from a Holobundle via the Holotheca CLI, segments text at sentence
boundaries, encodes segments with the fixed offline bge-small-zh-v1.5 ONNX
model (CLS pooling + L2 normalization, max 512 tokens, reject truncation),
and writes holo.semantic.index.v1 plus a build manifest binding source/model/
config digests.  Re-running with unchanged source and config is a no-op;
--force or changed digests rebuild.
"""
import argparse, hashlib, json, math, os, subprocess, sys, time
from pathlib import Path

def sha_bytes(b): return hashlib.sha256(b).hexdigest()
def sha_file(p): return sha_bytes(Path(p).read_bytes())
def canon(o): return json.dumps(o, sort_keys=True, separators=(',', ':'), ensure_ascii=False).encode()
def cache_entry_digest(key, vec):
    # Bind each cached vector to the exact text hash under which it is stored.
    # Editing/swapping only vector values leaves this digest stale and the
    # entry is ignored and recomputed.
    return sha_bytes(canon({'key': key, 'vector': vec}))

def segments_of(text):
    out = []; start = 0; i = 0
    while i < len(text):
        if text[i] in '。！？!?\n':
            j = i + 1
            if j < len(text) and text[i] != '\n' and text[j] in '”』）)"': j += 1
            seg = text[start:j]
            if seg.strip(): out.append((start, j, seg))
            start = j; i = j
        else: i += 1
    if start < len(text) and text[start:].strip(): out.append((start, len(text), text[start:]))
    return out

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--resources', required=True)
    ap.add_argument('--exe', required=True)
    ap.add_argument('--bundle', required=True)
    ap.add_argument('--table', default='docs')
    ap.add_argument('--key', default='id')
    ap.add_argument('--column', default='body')
    ap.add_argument('--out', required=True)
    ap.add_argument('--manifest', required=True)
    ap.add_argument('--force', action='store_true')
    ap.add_argument('--cache', required=True)
    ap.add_argument('--stop-after-batches', type=int, default=0)
    a = ap.parse_args()
    res = Path(a.resources).resolve(); sys.path.insert(0, str(res / 'offline'))
    os.environ.update(HF_HUB_OFFLINE='1', TOKENIZERS_PARALLELISM='false')
    import onnxruntime as rt, numpy as np, tokenizers
    rt.disable_telemetry_events()
    from tokenizers import Tokenizer
    assert (rt.__version__, tokenizers.__version__, np.__version__) == ('1.20.1', '0.21.4', '2.2.6')
    model = res / 'model/Xenova/onnx/model.onnx'
    tokpath = res / 'model/BAAI/tokenizer.json'
    cfgpath = res / 'model-config.json'
    cfg = json.loads(cfgpath.read_text('utf8'))
    cfg_digest = sha_bytes(canon(cfg))
    model_sha = sha_file(model)
    tok_sha = sha_file(tokpath)
    if cfg.get('model_sha256') and cfg.get('model_sha256') != model_sha: raise SystemExit('model.onnx SHA-256 does not match model-config.json; refusing')
    if cfg.get('tokenizer_sha256') and cfg.get('tokenizer_sha256') != tok_sha: raise SystemExit('tokenizer.json SHA-256 does not match model-config.json; refusing')
    if cfg.get('pooling') != 'CLS' or cfg.get('normalize') != 'L2' or cfg.get('max_length') != 512 or cfg.get('dimension') != 512: raise SystemExit('unsupported model config pooling/normalize/max_length/dimension')
    builder_cfg = {'segment_rule': 'sentence-delimiters-v1', 'max_length': 512, 'pooling': 'CLS', 'normalize': 'L2', 'batch_size': 4}
    build_digest = sha_bytes(canon({'model_config': cfg_digest, 'model_onnx_sha256': model_sha,
                                    'tokenizer_sha256': tok_sha, 'builder': builder_cfg}))
    src_digest = sha_file(a.bundle)
    manifest = Path(a.manifest)
    old = json.loads(manifest.read_text('utf8')) if manifest.exists() else None
    reuse_ok = False
    if old and not a.force and old.get('source_sha256') == src_digest and old.get('build_config_digest') == build_digest and Path(a.out).exists():
        try:
            out_bytes = Path(a.out).read_bytes()
            if hashlib.sha256(out_bytes).hexdigest() == old.get('index_sha256'):
                out_obj = json.loads(out_bytes)
                want_model = {'id': cfg['model_id'], 'dim': cfg['dimension'], 'revision': cfg['revision']}
                ok = out_obj.get('contract') == 'holo.semantic.index.v1' and out_obj.get('model') == want_model
                ok = ok and out_obj.get('source') == {'bundle_sha256': src_digest, 'table': a.table, 'column': a.column, 'key': a.key}
                ok = ok and old.get('table') == a.table and old.get('column') == a.column and old.get('key') == a.key
                ok = ok and old.get('source_sha256') == src_digest and old.get('source_bundle') == os.path.basename(a.bundle)
                ok = ok and isinstance(old.get('dimension'), int) and not isinstance(old.get('dimension'), bool) and old.get('dimension') == cfg['dimension']
                ok = ok and isinstance(old.get('row_count'), int) and not isinstance(old.get('row_count'), bool) and old.get('row_count') >= 0
                ok = ok and old.get('model_id') == cfg['model_id'] and old.get('model_revision') == cfg['revision'] and old.get('model_onnx_sha256') == model_sha and old.get('tokenizer_sha256') == tok_sha
                ok = ok and old.get('model_config_sha256') == cfg_digest and old.get('build_config') == builder_cfg and old.get('build_config_digest') == build_digest
                ok = ok and old.get('segment_rule') == builder_cfg['segment_rule'] and old.get('max_length') == 512
                ok = ok and isinstance(out_obj.get('segments'), list) and len(out_obj['segments']) == old.get('segment_count')
                for sg in out_obj.get('segments', []):
                    if not isinstance(sg, dict) or not all(k in sg for k in ('row_key','segment_index','byte_start','byte_end','original_byte_start','original_byte_end','text','vector')): ok = False; break
                    if not isinstance(sg.get('text'), str) or sg.get('byte_end') - sg.get('byte_start') != len(sg['text'].encode('utf8')): ok = False; break
                    if sg.get('original_byte_end') - sg.get('original_byte_start') != len(sg['text'].encode('utf8')): ok = False; break
                    vec = sg.get('vector')
                    if not isinstance(vec, list) or len(vec) != cfg['dimension'] or any(isinstance(x, bool) or not isinstance(x, (int, float)) or not math.isfinite(float(x)) for x in vec): ok = False; break
                    nrm = math.sqrt(sum(float(x) * float(x) for x in vec))
                    if not (nrm > 0.0) or abs(nrm - 1.0) > 1e-3: ok = False; break
                if ok:
                    # row_count is part of the manifest contract; verify against
                    # the actual source table rather than trusting the edit.
                    cp = subprocess.run([a.exe, 'sql', a.bundle, f'SELECT "{a.key}" AS row_key FROM "{a.table}"'], capture_output=True)
                    if cp.returncode != 0: raise SystemExit('source read failed while validating manifest: ' + cp.stderr.decode('utf8', 'replace'))
                    if len(json.loads(cp.stdout.decode('utf8'))) != old.get('row_count'): ok = False
                reuse_ok = ok
            if not reuse_ok: raise SystemExit('existing index/manifest is stale, damaged, or mismatched (table/column/model/config/digest); refusing up-to-date reuse; rebuild with --force or new paths')
        except SystemExit: raise
        except Exception as e:
            raise SystemExit('existing index/manifest cannot be verified: ' + str(e) + '; refusing up-to-date reuse')
    if reuse_ok:
        print(json.dumps({'status': 'up-to-date', 'source_sha256': src_digest, 'build_config_digest': build_digest})); return 0
    sql = f'SELECT "{a.key}" AS row_key, "{a.column}" AS body FROM "{a.table}" ORDER BY "{a.key}"'
    p = subprocess.run([a.exe, 'sql', a.bundle, sql], capture_output=True)
    if p.returncode != 0: raise SystemExit('source read failed: ' + p.stderr.decode('utf8', 'replace'))
    rows = json.loads(p.stdout.decode('utf8'))
    seen_keys = set()
    for row in rows:
        k = row.get('row_key')
        if isinstance(k, bool) or not isinstance(k, int): raise SystemExit(f'unsupported row key (must be integer for reversible index identity): {k!r}')
        if k in seen_keys: raise SystemExit(f'duplicate row key {k!r}; cannot publish index merging distinct source rows')
        seen_keys.add(k)
    segs = []
    for row in rows:
        text = row.get('body')
        if not isinstance(text, str): continue
        for si, (cs, ce, seg) in enumerate(segments_of(text)):
            bs = 0; be = len(seg.encode('utf8'))
            obs = len(text[:cs].encode('utf8')); obe = len(text[:ce].encode('utf8'))
            assert obe - obs == be and text.encode('utf8')[obs:obe].decode('utf8') == seg
            segs.append({'row_key': row['row_key'], 'segment_index': si, 'byte_start': bs, 'byte_end': be,
                         'original_byte_start': obs, 'original_byte_end': obe, 'text': seg})
    if not segs: raise SystemExit('no text segments')
    tok = Tokenizer.from_file(str(tokpath)); tok.no_truncation()
    tok.enable_padding(pad_id=tok.token_to_id('[PAD]'), pad_token='[PAD]')
    opt = rt.SessionOptions(); opt.intra_op_num_threads = 2; opt.inter_op_num_threads = 1
    sess = rt.InferenceSession(str(model), sess_options=opt, providers=['CPUExecutionProvider'])
    prefix = cfg['document_prefix']; vectors = []
    cache_path = Path(a.cache)
    cache_cfg = sha_bytes(canon({'model_config': cfg_digest, 'model_onnx_sha256': model_sha,
                                 'tokenizer_sha256': tok_sha, 'prefix': prefix, 'pooling': 'CLS', 'normalize': 'L2'}))
    cache = {'config_digest': cache_cfg, 'vectors': {}, 'entry_sha256': {}}
    if cache_path.exists():
        try:
            oldc = json.loads(cache_path.read_text('utf8'))
            old_entry_sha = oldc.get('entry_sha256') if isinstance(oldc.get('entry_sha256'), dict) else {}
            if oldc.get('config_digest') == cache['config_digest'] and isinstance(oldc.get('vectors'), dict):
                for vkey, vec in oldc.get('vectors', {}).items():
                    if (not isinstance(vec, list) or len(vec) != cfg['dimension'] or
                        any(isinstance(x, bool) or not isinstance(x, (int, float)) or not math.isfinite(float(x)) for x in vec)):
                        continue
                    nrm = math.sqrt(sum(float(x) * float(x) for x in vec))
                    if not (nrm > 0.0) or abs(nrm - 1.0) > 1e-3: continue
                    # Legacy caches without per-entry binding, or entries whose
                    # vector was altered/swapped after saving, are not reused.
                    if old_entry_sha.get(vkey) != cache_entry_digest(vkey, vec): continue
                    cache['vectors'][vkey] = vec
                    cache['entry_sha256'][vkey] = old_entry_sha[vkey]
        except Exception: pass
    missing = []; reuse = 0
    for s in segs:
        key = sha_bytes(s['text'].encode('utf8'))
        if key in cache['vectors']:
            s['vector'] = cache['vectors'][key]; reuse += 1
        else: missing.append((key, s))
    def save_cache():
        tmp = cache_path.with_suffix(cache_path.suffix + '.tmp')
        tmp.write_text(json.dumps(cache, ensure_ascii=False, separators=(',', ':')), encoding='utf8'); os.replace(tmp, cache_path)
    t0 = time.perf_counter(); batches = 0; encoded = 0; stopped = False
    for i in range(0, len(missing), 4):
        if a.stop_after_batches and batches >= a.stop_after_batches:
            stopped = True; break
        batch_items = missing[i:i+4]; batch_segs = [s for _, s in batch_items]
        batch = tok.encode_batch([prefix + s['text'] for s in batch_segs])
        for s, b in zip(batch_segs, batch):
            if len(b.ids) > 512: raise SystemExit(f"segment exceeds 512 tokens: row {s['row_key']} seg {s['segment_index']} ({len(b.ids)})")
        feed = {}
        for name, attr in [('input_ids', 'ids'), ('attention_mask', 'attention_mask'), ('token_type_ids', 'type_ids')]:
            feed[name] = np.asarray([getattr(b, attr) for b in batch], dtype=np.int64)
        v = sess.run(['last_hidden_state'], feed)[0][:, 0, :]
        if v.shape[1] != 512 or not np.isfinite(v).all(): raise SystemExit('invalid model output')
        norms = np.linalg.norm(v, axis=1, keepdims=True)
        if not np.all(norms > 0): raise SystemExit('zero embedding')
        v = v / norms
        for (key, s), vec in zip(batch_items, v):
            arr = [float(x) for x in vec]; s['vector'] = arr; cache['vectors'][key] = arr; cache['entry_sha256'][key] = cache_entry_digest(key, arr); encoded += 1
        batches += 1; save_cache()
        vectors.append(len(batch))
    if stopped:
        save_cache(); print(json.dumps({'status': 'cancelled-incomplete', 'cached_vectors': len(cache['vectors']), 'encoded_batches': batches, 'reused': reuse})); return 3
    idx = {'contract': 'holo.semantic.index.v1',
           'model': {'id': cfg['model_id'], 'dim': cfg['dimension'], 'revision': cfg['revision']},
           'source': {'bundle_sha256': src_digest, 'table': a.table, 'column': a.column, 'key': a.key},
           'segments': segs}
    Path(a.out).write_text(json.dumps(idx, ensure_ascii=False, separators=(',', ':')), encoding='utf8')
    man = {'builder': 'build_semantic_index.py', 'source_bundle': os.path.basename(a.bundle), 'source_sha256': src_digest,
           'model_id': cfg['model_id'], 'model_onnx_sha256': model_sha, 'tokenizer_sha256': tok_sha,
           'model_config_sha256': cfg_digest, 'build_config': builder_cfg, 'build_config_digest': build_digest,
           'dimension': cfg['dimension'], 'segment_count': len(segs), 'row_count': len(rows),
           'table': a.table, 'column': a.column, 'key': a.key,
           'segment_rule': builder_cfg['segment_rule'], 'max_length': 512,
           'model_revision': cfg['revision'],
           'index_sha256': sha_file(a.out), 'elapsed_ms': round((time.perf_counter()-t0)*1000, 1),
           'encoded_segments': encoded, 'reused_segments': reuse, 'encoded_batches': batches}
    manifest.write_text(json.dumps(man, ensure_ascii=False, indent=1), encoding='utf8')
    print(json.dumps(man))
    return 0
if __name__ == '__main__': sys.exit(main())
