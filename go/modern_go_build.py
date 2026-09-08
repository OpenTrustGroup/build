#!/usr/bin/env python3
# Copyright 2026 Open Trust Group. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

"""Builds a host Go tool with the go-modern toolchain in GOPATH mode.

The 2018 tree's own Go predates //go:embed, so modern FIDL host tools such as
fidlgen_rust are built with the go-modern CIPD toolchain instead. That
distribution is trimmed in two ways a plain `go build` cannot handle: its
toolchain binaries are flattened under pkg/tool/ rather than
pkg/tool/<goos>_<goarch>/, and it ships no pkg/include assembly headers.

Rather than editing the shared (and possibly read-only) prebuilt in place, stage
a writable GOROOT overlay under the GN target's gen dir: symlink the toolchain's
top-level entries, point pkg/tool/linux_amd64 at the flattened pkg/tool, and copy
the assembly headers from src/runtime. The overlay lives entirely under the build
output dir, so the build stays hermetic and safe under parallel GN actions.

Only the linux-x64 host is supported (the sole host in this tree), so the tool
directory name and GOOS/GOARCH are fixed.
"""

import argparse
import glob
import os
import shutil
import subprocess
import sys
import tempfile

_GOOS = "linux"
_GOARCH = "amd64"
_TOOL_SUBDIR = "linux_amd64"


def _symlink(target, link):
    # Idempotent and concurrency-safe: os.path.exists() follows symlinks, so it
    # cannot reliably guard a possibly-broken link. Just create it and treat an
    # existing link (from a prior or concurrent invocation) as success.
    try:
        os.symlink(target, link)
    except FileExistsError:
        pass


def _atomic_copy(src, dst):
    # Copy through a temp file in the destination dir so a concurrent reader
    # never sees a half-written header.
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(dst))
    os.close(fd)
    shutil.copyfile(src, tmp)
    os.replace(tmp, dst)


def stage_goroot(go_root, overlay):
    """Stages a writable GOROOT overlay; the prebuilt is only ever read."""
    os.makedirs(os.path.join(overlay, "pkg", "tool"), exist_ok=True)
    include_dir = os.path.join(overlay, "pkg", "include")
    os.makedirs(include_dir, exist_ok=True)

    for entry in ("bin", "src", "lib", "api", "VERSION", "go.env"):
        src = os.path.join(go_root, entry)
        if os.path.exists(src):
            _symlink(src, os.path.join(overlay, entry))

    # The go-modern distribution flattens the tool binaries into pkg/tool.
    _symlink(os.path.join(go_root, "pkg", "tool"),
             os.path.join(overlay, "pkg", "tool", _TOOL_SUBDIR))

    # It ships no pkg/include assembly headers; copy them from the runtime.
    for header in glob.glob(os.path.join(go_root, "src", "runtime", "*.h")):
        dest = os.path.join(include_dir, os.path.basename(header))
        if not os.path.exists(dest):
            _atomic_copy(header, dest)

    return overlay


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--go-root", required=True, help="go-modern GOROOT")
    parser.add_argument("--goroot-overlay", required=True,
                        help="writable GOROOT overlay dir (under gen)")
    parser.add_argument("--gopath", required=True, help="GOPATH source root")
    parser.add_argument("--gocache", required=True, help="writable build cache")
    parser.add_argument("--output", required=True, help="output binary path")
    parser.add_argument("--package", required=True, help="import path to build")
    args = parser.parse_args()

    goroot = stage_goroot(os.path.abspath(args.go_root),
                          os.path.abspath(args.goroot_overlay))

    env = dict(os.environ)
    env.update({
        "GOROOT": goroot,
        "GOPATH": os.path.abspath(args.gopath),
        "GOCACHE": os.path.abspath(args.gocache),
        "GO111MODULE": "off",
        "GOTOOLCHAIN": "local",
        "GOOS": _GOOS,
        "GOARCH": _GOARCH,
        "CGO_ENABLED": "0",
    })
    os.makedirs(env["GOCACHE"], exist_ok=True)
    output = os.path.abspath(args.output)
    os.makedirs(os.path.dirname(output), exist_ok=True)

    go_bin = os.path.join(goroot, "bin", "go")
    return subprocess.call(
        [go_bin, "build", "-o", output, args.package], env=env)


if __name__ == "__main__":
    sys.exit(main())
