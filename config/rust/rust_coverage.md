# Rust source-based code coverage

LLVM source-based coverage for the GN-native rust tests that run under
`/system/test/rust` in the QEMU image. It produces per-line/region coverage as
an `llvm-cov` text report and an HTML tree.

## How it works

The 2018 kernel cannot use the modern `fx coverage` stack (DebugData FIDL, the
Test Runner Framework, `covargs`), so coverage is assembled from three pieces:

1. **Instrumentation** — `//build/config/rust:coverage` adds `-Cinstrument-coverage`
   and `-Cllvm-args=-runtime-counter-relocation=true` to every rust test binary
   when the `rust_coverage` build arg is set.

2. **On-device delivery** — Fuchsia's native continuous mode. The LLVM profile
   runtime's startup constructor relocates the live counters into a VMO it maps
   and publishes to the loader data sink, then updates them in place as the test
   runs; the final counts are read from the published VMO after the process
   exits. Because the VMO is published at startup and shared with the loader,
   coverage survives a test that aborts or panics with no clean exit.

   The runtime uses modern zircon syscall ABIs, so `std_runtime` shims the two
   the 2018 kernel spells differently — `_zx_vmo_create` (drops the
   `ZX_VMO_RESIZABLE` option the kernel rejects) and `_zx_vmar_map` (reorders the
   arguments) — and renames each published VMO (`__sanitizer_publish_data`
   wrapper) so per-process profiles do not collide. The loader files each VMO
   into the guest tmpfs at `/tmp/llvm-profile/unnamed.<koid>.profraw`. Because
   `-Zpanic_abort_tests` runs each `#[test]` in its own subprocess, one test
   binary emits one profile per test plus the harness (e.g.
   `interval_tree_lib_test` leaves 41). The per-koid names keep them from
   colliding; a harvest merges them all.

3. **Host reporting** — `fx coverage` (see `scripts/devshell/coverage`) drives the
   harvest and runs `llvm-profdata` / `llvm-cov` from the in-tree `rust-modern`
   and `clang-modern` toolchains (both LLVM 23, format-matched to the instrumented
   binaries).

## Usage

```sh
# 1. Build an instrumented image.
fx set garnet-x64 --args 'rust_coverage=true'
fx build-zircon && fx build      # (or: ninja -C out/garnet-x64)

# 2. Boot it (leave this running).
fx run -k -n

# 3. From another shell, collect coverage for one or more test binaries.
fx coverage --html /tmp/cov interval_tree_lib_test async_utils_lib_test
```

`<test>` is the binary name as installed under `/system/test/rust`. `fx coverage`
clears the sink, runs each test, harvests every profile it leaves, merges them,
and prints an `llvm-cov` report against the unstripped binaries under
`out/garnet-x64/obj`. `--html <dir>` also writes an HTML report tree. The merged
profile is left at `<build-dir>/coverage/coverage.profdata`.

## Notes

- Coverage is global: `//build/config/rust:coverage` is applied to every
  `rustc_library` and `rustc_binary` unit test, so no per-crate opt-in is needed.
- `fx coverage` does not boot QEMU; boot it yourself with `fx run -k -n` first.
- Coverage is captured even from a test that aborts or panics, because the
  counters live in a VMO the runtime publishes before the test runs.
