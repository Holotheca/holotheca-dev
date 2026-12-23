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
