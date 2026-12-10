# Holotheca dev workspace

This repository is the development/integration workspace for the first
Holotheca vertical slice. It is not the source of truth for any component;
each component lives in its own repository under `repos/`.

## Layout

```
F:\Code\16_Holotheca\
  repos/
    holotheca-spec/          C ABI headers + schemas
    holotheca-platform/      C dynamic-library loader
    holotheca-core/          C plugin registry + host services
    holotheca-sdk/           C/Zig plugin author helpers
    holotheca-driver-paged/  Zig paged-payload driver plugin
    holotheca-query-text/    Zig text-filter query plugin
    holotheca-cli/           Zig CLI
    holotheca-conformance/   ABI/conformance harness
    holotheca-dev/           this workspace
  .work/build/               build outputs (gitignored)
  docs/                      architecture/research notes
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

## Current slice

- C ABI v1: `holotheca-spec/include/holotheca/plugin.h`
- Runtime plugin loading: `holotheca-platform` + `holotheca-core`
- Two real plugins: `driver-paged`, `query-text`
- CLI: `holotheca demo|plugins|query`
- End-to-end fixture: `fixtures/unit-demo`

## Not yet implemented

- `.holo` package/generation lifecycle (`build/verify/pack/unpack/open`)
- manifest JSON parsing / capability registry
- Arrow C Data data plane (currently JSON control + JSON responses)
- WASM/process plugin tiers
- CI workflows and release artifacts
- Full license texts (SPDX headers are present)
