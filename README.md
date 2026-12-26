# Holotheca

Holotheca provides a command-line host and plugins for reading, searching and
packaging collections of documents and tables. This repository pins the
component repositories and provides the build and integration scripts.

[Download v0.4.1 for Windows or get the complete source](https://github.com/Holotheca/holotheca-dev/releases/tag/v0.4.1).

Use `search text` to rank passages in one file and `search sources` to
search a collection. The Windows ZIP includes a small example and optional
synonym, Pinyin and vector plugins. The [search tools](tools/search/README.md)
describe how to use local model files for hybrid retrieval.

## Build v0.4.1 on Windows

Start in an empty directory with Git, PowerShell and Zig 0.17.1. Clone the
workspace and its twelve dependencies at the pinned revisions.

~~~powershell
git clone --branch v0.4.1 --depth 1 https://github.com/Holotheca/holotheca-dev.git repos/holotheca-dev
Get-Content repos/holotheca-dev/repos.yaml | ForEach-Object {
    if ($_ -match '^  (holotheca-[a-z-]+):$') { $repo = $Matches[1] }
    if ($_ -match '^    commit: ([a-f0-9]{40})$') {
        $pin = $Matches[1]
        git clone --branch v0.4.1 --depth 1 "https://github.com/Holotheca/$repo.git" "repos/$repo"
        if ($LASTEXITCODE -ne 0 -or (git -C "repos/$repo" rev-parse HEAD) -ne $pin) {
            throw "Checkout failed or unexpected revision for $repo"
        }
    }
}
~~~

For a complete source workspace, start with the quick start commands below.
GitHub's automatic source archive contains only this integration repository.

## Query a file

After building, try this read-only query on a small local CSV file.

~~~powershell
@('title,city', 'Atlas,London', 'Gazette,Paris', 'Journal,Paris') |
    Set-Content -Encoding ascii -NoClobber -LiteralPath .\books.csv
.\.work\build\holotheca.exe sql .\books.csv "SELECT city, COUNT(*) AS total FROM books GROUP BY city ORDER BY city"
~~~

The counts are 1 for London and 2 for Paris.
See the [release notes](CHANGELOG.md), [SQL reference](https://github.com/Holotheca/holotheca-spec/blob/v0.4.1/docs/query-v1.md)
and [CLI guide](https://github.com/Holotheca/holotheca-cli/blob/v0.4.1/README.md).
The [ZIM reader](https://github.com/Holotheca/holotheca-driver-zim/tree/v0.4.1)
and [DuckDB bridge](https://github.com/Holotheca/holotheca-query-duckdb/tree/v0.4.1)
are optional experiments. Their revisions are recorded in [optional.yaml](optional.yaml).

## Layout

```
Holotheca\
  repos/
    holotheca-spec/          C ABI headers + schemas
    holotheca-platform/      C dynamic-library loader
    holotheca-components-base/  Storage, SQL and indexing libraries
    holotheca-driver-dir/    Directory driver
    holotheca-driver-table/  Delimited table driver
    holotheca-query-align/   Alignment plugin
    holotheca-core/          C plugin registry + host services
    holotheca-sdk/           C/Zig plugin author helpers
    holotheca-driver-paged/  Zig paged-payload driver plugin
    holotheca-query-text/    Zig text-filter query plugin
    holotheca-cli/           Zig CLI
    holotheca-conformance/   ABI/conformance harness
    holotheca-dev/           this workspace
  .work/build/               build outputs (gitignored)
```

## Quick start

```powershell
# Zig 0.17.1 is required.
.\repos\holotheca-dev\scripts\build.ps1
.\repos\holotheca-dev\scripts\demo.ps1
```

Expected output:

```
loaded 2 plugins
plugin[0] {"id":"driver-paged",...}
plugin[1] {"id":"query-text",...}
{"page":2,"text":"第二页：包含 abc 的测试文本。"}
{"op":"filter","count":2,"needle":"abc"}
```

## Toolchain

- Zig `0.17.1`
- C compiler: `zig cc` (used for the C platform/core objects)
- Windows target: `x86_64-windows-gnu`

## Runtime

The host uses plugin ABI 4. The demo loads the paged driver and text query
plugin. Directory, table and alignment plugins are also built. The native
file query engine reads Holobundle v1 directly.

## Release tooling

All of it lives in `scripts/`. Nothing here creates a git tag, pushes, signs or
publishes; every script is read-only with respect to the repositories.

| Script | Purpose |
|---|---|
| `check-release.ps1` | Release gate. With no argument it verifies the 12 pins in `repos.yaml`; with `-Manifest` it verifies exactly the scope a candidate manifest declares: pin commits, clean trees, artifact digests, target tags, cold start and signing. |
| `write-candidate.ps1` | Writes a JSON manifest for one of three kinds: `development-snapshot`, `release-candidate`, `formal-release`. Each kind has its own rule set, and anything the script could not establish is recorded as `unverified` with a reason instead of being dropped. |
| `test-release-gate.ps1` | Black-box evidence harness. Creates throwaway git repositories in `%TEMP%`, proves every tag outcome (`ok`, `MISSING`, `NOT-FETCHED`, `MISMATCH`) and every exit code in both directions, then removes the temp tree. |
| `release-common.ps1` | Shared helpers for the three scripts above: pin parsing, git state, tag resolution with remote probing, toolchain probes, evidence-log checks. Dot-sourced; not a command-line entry point. |

`check-release.ps1` exit codes:

| Code | Meaning |
|---:|---|
| 0 | `PASS`, or `PASS (PARTIAL)` with every unverified check named |
| 1 | `FAIL`: a required check failed (pin drift, artifact digest mismatch, missing / moved / unfetched tag) |
| 2 | `INCOMPLETE`: a required check could not be verified (for example a formal release with cold start or signing skipped) |
| 3 | usage, manifest or path error |

The three tag outcomes are deliberately distinct: `MISSING` means the tag is
absent locally and the remote does not advertise it either, `NOT-FETCHED` means
the remote has it but this clone does not (the gate prints the exact
`git fetch` command), and `MISMATCH` means the tag resolves to another commit.
A candidate manifest never needs formal tags to exist; a formal release does and
returns non-zero when one is missing or moved.

```powershell
# development snapshot of this machine (manifest outside every checkout)
.\repos\holotheca-dev\scripts\write-candidate.ps1 -Out .work\release\dev.json

# release candidate: pins, clean trees, toolchain and digests; tags optional
.\repos\holotheca-dev\scripts\write-candidate.ps1 -Kind release-candidate -Tag v0.4.1
.\repos\holotheca-dev\scripts\check-release.ps1 -Manifest .work\release\release-candidate-<stamp>.json

# formal release: every target tag must resolve, cold start and signing must be verified
.\repos\holotheca-dev\scripts\check-release.ps1 -Tag v0.4.1 -Kind formal-release

# evidence that the gate classifies every tag outcome correctly
.\repos\holotheca-dev\scripts\test-release-gate.ps1
```

Cold start and signing are never assumed. Use `-SkipCold` / `-SkipSignature` to
skip them explicitly (each is then reported as `UNVERIFIED` individually), or
pass `-ColdEvidence <log>` / `-SignatureEvidence <log>` to point at a recorded
run whose last non-empty line is `check-cold: ok` / `sign-release: verified`;
the gate records the log digest and says that it is attestation. Remote tag
probing can be disabled with `-NoRemote` for offline runs. Both shells are
supported, and the harness must pass under both:

```powershell
powershell.exe -NoProfile -File .\repos\holotheca-dev\scripts\test-release-gate.ps1
pwsh -NoProfile -File .\repos\holotheca-dev\scripts\test-release-gate.ps1
```

All new scripts are ASCII-only on purpose: Windows PowerShell 5.1 decodes a
BOM-less `.ps1` as ANSI, so a single non-ASCII literal can break parsing in one
of the two shells.

## M4 integration gates (WP06/I4)

Both shells run the same small-sample gate; run `check-all.ps1` from an
isolated workspace mirror (or with isolated caches) so the tracked repo caches,
`.work/build` and ignored table CSVs are not disturbed:

```powershell
$dev = 'repos/holotheca-dev/scripts'
powershell.exe -NoProfile -File "$dev/check-all.ps1" -LogRoot <log-dir>
& '<pwsh7>\pwsh.exe' -NoProfile -File "$dev/check-all.ps1" -LogRoot <log-dir>
```

- **Small sample (default)**: `check-all.ps1` runs pins, contract, build-each,
demo, plugin-lock, `conformance/run.ps1` (which now also runs the WP06 M4
integration sample and every WP02-WP05 harness) and docs. `bench-full.ps1` is
registered but skipped, so the 2.7 GB corpus is never built by default.
- **Explicit full entry**: `check-all.ps1 -Full` (or `ci.ps1 -Full`) sets
`HOLO_RUN_BENCH=1` for `conformance/run.ps1`, which then also runs
`tests/bench-full.ps1` on the real read-only corpus copy. A direct invocation
is equivalent: `conformance/tests/bench-full.ps1 -Cli <exe> -RepoRoot <ws>
-OutputDir <dir>`.
- **M4 cross-package sample**:
`scripts/m4-integration.ps1 -Cli <holotheca.exe> [-RepoRoot <ws>] [-WorkDir <dir>]`
is a focused J01-J05/J08 flow (store -> legacy/v1 index -> SQL/CLI ->
cross-environment mount; history + shared pool -> policy/GC -> standalone
release -> cold offline replay; index and release tamper negatives; missing
volume and pool-reclaim protections). J01's region/composition/provenance
depth stays in `conformance/tests/object-actions.ps1`, which `run.ps1` runs.
It is registered in `conformance/run.ps1`, so `check-all.ps1` (both shells)
runs it automatically.
- **Release verifier hardening**: C verify and `check_release.py` both now
require `volumes/` and `index/` to exist as directories (empty allowed only
when the structure is empty), reject a same-named regular file, reject
non-string `warnings` elements and 0 `entries`, and agree on these cases. The
C structural-type precheck runs before catalog/index pin reads, so a regular
file at `volumes` **or** `index` maps to exit 16 (UNTRUSTED) for standalone,
reference-with-included and 0-included reference releases (also non-string
warnings); a missing required directory maps to exit 14 (OFFLINE); see
`holotheca-spec/docs/release-v1.md` section 6.
