# Rust source-based code coverage

LLVM source-based coverage for the GN-native rust tests that run under
`/system/test/rust` in the venus HEE image. It produces per-line/region coverage
as an `llvm-cov` text report and an HTML tree.

## How it works

The 2018 kernel cannot use the modern `fx coverage` stack (DebugData FIDL, the
Test Runner Framework, `covargs`), and nebula has no ssh and no netstack, so
neither the profile nor the harvest can leave the target the way upstream's
does. Coverage is assembled from four pieces instead:

1. **Instrumentation** — `//build/config/rust:coverage` adds
   `-Cinstrument-coverage` to every rust test binary when the `rust_coverage`
   build arg is set, plus `-Cllvm-args=-runtime-counter-relocation=false`.

   That flag is the load-bearing one. Fuchsia is the target LLVM turns counter
   relocation on for by default, which is what upstream's continuous mode needs:
   the instrumented code then updates its counters through a bias into a VMO the
   profile runtime publishes to the loader's data sink, and the harvest reads the
   file the loader wrote. On nebula the tests run from the **console shell**,
   whose loader is served by devmgr, and a published sink never becomes a file
   there: the loader files it by opening `/tmp` in its own process
   (`loader_service_publish_data_sink_fs` in
   `zircon/system/ulib/loader-service/loader-service.c`), which devmgr does not
   have, so every publish fails with `ZX_ERR_NOT_FOUND` and logs `dlsvc: cannot
   open /tmp for data-sink "llvm-profile"`. Anything counted into that VMO is
   lost with it, and every run reports 0%. With relocation off, the counters stay
   in the binary's `__llvm_prf_cnts` section, where the profile runtime's buffer
   and merge APIs can reach them.

   Fixing the loader is not an option here: zircon userspace cannot be rebuilt in
   this checkout.

2. **On-target delivery** — `std_runtime` (`//garnet/lib/rust/crates/shim/std_runtime`)
   registers an `atexit` hook the first time the profile runtime publishes its
   VMO, and each test process writes its own profile at exit:
   `__llvm_profile_write_buffer` serialises the section counters into
   `/tmp/llvm-profile/profile.profraw`, and, if that file already exists,
   `__llvm_profile_merge_from_buffer` folds the earlier counts into the live ones
   first. `-Zpanic_abort_tests` runs each `#[test]` in its own subprocess, so a
   test binary produces one profile per test — `fxfs_lib_test` produces 243 — and
   the merge collapses them into a single file of a few kilobytes rather than
   megabytes of profiles crossing a serial console.

   `std_runtime` also shims what the runtime's startup constructor needs from
   this kernel: `_zx_vmo_create` drops the `ZX_VMO_RESIZABLE` option the 2018
   kernel rejects, and the `__sanitizer_publish_data` wrapper renames each
   published VMO so per-process profiles do not collide. `_zx_vmar_map`
   passes through on Nebula's zircon and, on NORA's (`zircon_nora`), moves
   the flags from second to after the length, the order that kernel takes;
   there it refuses any option but `ZX_VM_PERM_READ | ZX_VM_PERM_WRITE` with
   `ZX_ERR_INVALID_ARGS`, so a runtime that starts passing another flag
   shows as `LLVM Profile: failed to map the VMO: ZX_ERR_INVALID_ARGS` and
   no profile. All are wired with `-Wl,--wrap` from
   `//build/config/rust:coverage`.

   `--wrap` applies to the whole link. On NORA's zircon, C and C++ built
   against `<zircon/syscalls/nebula.h>` or the legacy zx library already call
   `_zx_vmar_map` in that kernel's order, so a Rust test that links such an
   object (through `non_rust_deps`) would have those maps reordered a second
   time in a coverage build, and they would fail (`ZX_ERR_BAD_HANDLE`, or
   `ZX_ERR_INVALID_ARGS` when the offset is not 0). No Rust test links one
   today.

   A test that aborts without running its `atexit` handlers leaves no profile.
   Upstream's continuous mode does survive that; this does not.

3. **Off-target delivery** — `/system/bin/profile_dump`
   (`//garnet/bin/coverage/profile_dump`, packaged only when `rust_coverage` is
   set) prints each profile on the console, framed and base64 encoded:

   ```
   ===PROFILE-BEGIN <name> <byte-count> <crc32>===
   <base64, 76 columns>
   ===PROFILE-END===
   ```

   The byte count and CRC-32 are what make a lossy console safe to use: a
   profile that arrives short or damaged is reported as an error, because it
   would otherwise read as missing coverage. `profile_dump --reset` clears the
   directory before a run, and a dumped profile is unlinked as it leaves.

4. **Host reporting** — `fx coverage` (`scripts/devshell/coverage` and
   `scripts/devshell/lib/coverage.py`) boots venus through the same
   `VenusSerialBackend` that `fx ci-run` uses, runs each test on the HEE serial
   console, decodes the frames, and runs `llvm-profdata` / `llvm-cov` from the
   in-tree `rust-modern` and `clang-modern` toolchains against the unstripped
   binaries under the build directory's `obj/`.

## Usage

An instrumented build belongs in its own build directory: the one that gates CI
must stay uninstrumented.

```sh
# 1. Configure and build an instrumented image.
fx set-venus venus-ci --tee nebula out/venus-ci-cov --args 'rust_coverage=true'
fx --config .config-cov build

# 2. Collect coverage. This boots venus itself and shuts it down afterwards.
fx --config .config-cov coverage interval_tree_lib_test
fx --config .config-cov coverage --html out/venus-ci-cov/arm64/coverage/html \
  vfs_lib_test fxfs_lib_test
```

`fx coverage --list` prints the test binaries the image carries. Each is named
as it is installed under `/system/test/rust`. Profiles, per-test `.profdata`,
console logs and reports land in `<build-dir>/coverage/`.

Useful options: `--timeout` (seconds for one test binary; an instrumented
`--test-threads=1` run takes far longer than the same test under CI),
`--test-args` (default `--test-threads=1`), `--output-dir`, and `--html`.

The exit status is 0 when everything was collected and every test passed, 2 when
a test failed (the coverage is still reported), and 1 when a profile could not be
collected.

## Notes

- Coverage is global: `//build/config/rust:coverage` is applied to every
  `rustc_library` and `rustc_binary` unit test, so no per-crate opt-in is needed.
- `--test-threads=1` is not just for speed of the merge: the merge file has no
  lock, and memfs has no `flock`, so two test processes finishing at once would
  race.
- `fx coverage` binds the same serial ports as `fx ci-run` (54320-54322). An
  interactive `fx run-venus` or a CI run holding them makes it fail to start.
- The decoder is covered by a host self-test,
  `scripts/devshell/tests/coverage_decode_test.py`, which runs in CI as
  `ci.selftest.coverage_decode`.
