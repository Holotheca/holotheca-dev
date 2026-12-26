# Optional search tools

Use the Windows CLI from [v0.4.1](https://github.com/Holotheca/holotheca-dev/releases/tag/v0.4.1) or build it from source. To build a single optional operator from the complete source tree, enter its repository under `repos/` and run `zig build -Doptimize=ReleaseFast`. The SDK and specification must be sibling repositories. Use the matching plugin lock from the Windows package only with its original binary.

## Local semantic queries

The scripts use Python 3.12 with NumPy 2.2.6, ONNX Runtime 1.20.1 CPU and tokenizers 0.21.4. Install these packages in an isolated Python environment. Supply the following local files under a trusted resource directory. Do not place untrusted Python code in its `offline` subdirectory.

- Copy `model-config.json` from this directory to the resource root.
- Place the ONNX model at `model/Xenova/onnx/model.onnx` from `Xenova/bge-small-zh-v1.5` at the configured revision.
- Place the matching tokenizer at `model/BAAI/tokenizer.json` from `BAAI/bge-small-zh-v1.5` at the configured base revision.

Check redistribution and usage rights separately. The scripts verify file digests. The configuration uses 512-dimensional CLS vectors, L2 normalization and a 512-token limit. Segments over the limit fail explicitly. The input should have a unique integer key. A lexical query checks duplicate keys only within its retrieved window.

With the Windows ZIP extracted under `bin`, resources under `resources`, and this directory as the working directory, run the following in PowerShell.

~~~powershell
python -B build_semantic_index.py --exe .\bin\holotheca.exe --resources .\resources --bundle .\bin\examples\cities.holobundle --out index.json --manifest index.manifest.json --cache index.cache.json
python -B product_hybrid_query.py --exe .\bin\holotheca.exe --resources .\resources --bundle .\bin\examples\cities.holobundle --index index.json --query "上海" --channel hybrid --top 2 --plugin-lock .\bin\plugins\semantic.lock
~~~

Use `--channel lexical` to avoid loading a model or `--channel semantic` to use only vector ranking. Hybrid ranking uses reciprocal rank fusion with a default constant of 60. See `query_semantic_offline.py --help` for direct vector retrieval.

## Regional variants

`regional_query.py` runs a preferred conversion and a bounded set of alternatives. Supply both a compiled Holotheca conversion table with `--dict` and the matching local OpenCC dictionary directory with `--opencc-dicts`. The tool records the branch and source rule for each alternative. Review the dictionary license before distributing tables.
