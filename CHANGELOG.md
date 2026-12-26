# Holotheca v0.4.1

This patch corrects source row positions and synonym rule attribution in search results.

## What changed

- Multi-source and native synonym search now report the original zero-based row index even when earlier rows contain NULL text. Grouped results and cached results keep the same source positions.
- Native synonym search preserves full rule IDs, including commas, quotes and backslashes. Long attribution lists retain every distinct contributing ID and the strongest weight. Equivalent rules count as one alternative.

## Upgrading

Replace the Windows CLI and restart multi-source queries from page one. Discard saved offsets and page tokens. The new v5 snapshots reject earlier tokens. The v3 source cache is rebuilt on demand. Existing Holobundle files and plugin ABI 4 remain compatible.

If you saved v0.4.0 search results from columns containing NULL values, rerun those searches before relying on row positions. Recheck saved synonym attributions if you use them for auditing.

## Downloads

- `holotheca-v0.4.1-windows-x86_64.zip` contains the updated CLI, eight plugins, example data and locks.
- `holotheca-v0.4.1-source.zip` contains all 18 repositories. GitHub's automatic source archives contain only the integration repository.
- `holotheca-v0.4.1-zim-windows-x86_64.zip` contains the optional experimental ZIM reader and SQL driver.
- `SHA256SUMS` lists the digests of all three ZIP files.

The Windows packages and plugin locks are unsigned. The plugin and ZIM binaries are unchanged from v0.4.0. No trained models or complete language dictionaries are bundled. Broader retrieval quality and resource exhaustion tests remain open. An early Windows Ctrl+Break interruption can exit before the CLI prints a diagnostic. Check the exit status before using results.

[CLI guide](https://github.com/Holotheca/holotheca-cli/blob/v0.4.1/README.md) · [Query reference](https://github.com/Holotheca/holotheca-spec/blob/v0.4.1/docs/query-v1.md)

# Holotheca v0.4.0

Find matching passages in local Holobundles and trace each result back to its source. Use `search text` for one file or `search sources` for a manifest of files. The native search engine runs without a server or a model.

## What's new

- Rank text with BM25. Request snippets, highlights, phrase counts and evidence in original UTF-8 byte coordinates.
- Compare Unicode text with NFC or compatibility folding. Use local mapping tables for regional variants, or match complete tokens with bounded edit distance.
- Search across sources with global ranking, explicit partial results and an optional per-source cache. Restart from the first page after an interruption or an upgrade. Discard old tokens and offsets.
- Expand synonyms, search by Pinyin or rank vectors with optional ABI 4 plugins. Equivalent synonym rules use the highest matching weight. The native and plugin paths preserve rule attribution.
- Use the optional Python tools for offline embedding and reciprocal rank fusion. Supply your own licensed model and language resources.

## Downloads

| File | Contents |
| --- | --- |
| `holotheca-v0.4.0-windows-x86_64.zip` | Unsigned Windows CLI, five existing plugins, three optional search plugins, locks and small examples |
| `holotheca-v0.4.0-source.zip` | All 18 repositories at the published revisions, with the workspace under `repos/` |
| `holotheca-v0.4.0-zim-windows-x86_64.zip` | Optional experimental ZIM reader and SQL driver |
| `SHA256SUMS` | SHA-256 digests of the three archives |

Verify each archive before extracting. GitHub's automatic source archives contain only the integration repository. Use the complete source ZIP to build offline.

## Compatibility and limits

Holobundle v1 and plugin ABI 4 are unchanged. Existing C callers can keep using `HoloQueryOptions`. The versioned `HoloQueryOptionsV2` entry point adds scan limits.

The Windows packages and locks are unsigned. The broader search evaluation is still open, including independent graded relevance judgments, unanswerable queries, full-scale performance and resource exhaustion tests. The sample tables illustrate the formats and have limited coverage. The Pinyin plugin requires strict tone input. Semantic index construction uses unique integer keys and rejects oversized segments. The optional ZIM package does not include libzim or Xapian.

[CLI guide](https://github.com/Holotheca/holotheca-cli/blob/v0.4.0/README.md) · [Query reference](https://github.com/Holotheca/holotheca-spec/blob/v0.4.0/docs/query-v1.md) · [Search tools](https://github.com/Holotheca/holotheca-dev/tree/v0.4.0/tools/search)

# Holotheca v0.3.0

Query existing Holobundle v1 files directly from the command line. No database
server, import step or format migration is required. The native engine remains
the default and the host plugin ABI remains at version 4.

## Read-only SQL

- Filter, group, join and sort records across selected files. Attach additional
  sources with `--attach alias=path`. Native sources include Holobundle, CSV,
  TSV, JSON and JSON Lines. Store directories retain the original SQL path
  and can opt into the unified engine.
- Use `EXPLAIN` to inspect access paths, including catalog counts, primary-key
  lookups and full-text searches. Use `--lines` for streaming output.
- Request `--evidence` on supported queries to inspect row identities,
  digests and matching byte ranges. Check the exit status before relying on
  streamed results. Interrupted output may contain only part of the result.

## Optional components

- The [ZIM driver](https://github.com/Holotheca/holotheca-driver-zim/tree/v0.3.0)
  exposes entries, links and image references. Native Xapian queries require
  a separate adapter, which is not included.
- The [DuckDB bridge](https://github.com/Holotheca/holotheca-query-duckdb/tree/v0.3.0)
  is a source prototype for analytical queries over selected bundles.
  It requires an external DuckDB runtime. Cancellation is cooperative and
  may take longer than the requested timeout.

## Compatibility

The native engine implements a SQL subset. Some high-precision floating-point
formatting differs from SQLite. Memory budgets apply to selected operators.
Some queries can use temporary files. See the [query reference](https://github.com/Holotheca/holotheca-spec/blob/v0.3.0/docs/query-v1.md)
for supported syntax, evidence coverage and resource limits.
