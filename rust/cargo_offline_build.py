#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-3-Clause

# Copyright 2026 Open Trust Group. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

"""Builds one binary of a Cargo workspace offline, for the GN action in
//build/rust/cargo_offline_binary.gni.

Cargo resolves every crate from the workspace's vendored directory and
never touches the network, the user's ~/.cargo, or a registry cache:
CARGO_HOME and the target directory both live in the build directory.
The binary is copied to --output, and Cargo's dep-info for it becomes
the action's depfile.
"""

import argparse
import os
import shutil
import subprocess
import sys


def cargo_env_triple(triple):
    return triple.upper().replace('-', '_')


def write_depfile(cargo_dep_info, output, depfile):
    # Cargo writes "<abs binary>: <dep> <dep> ...", with spaces in paths
    # escaped by a backslash; GN wants the action's output as the target.
    with open(cargo_dep_info) as f:
        text = f.read()
    _, _, deps = text.partition(': ')
    with open(depfile, 'w') as f:
        f.write('%s: %s\n' % (output, deps.strip()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cargo', required=True)
    parser.add_argument('--rustc', required=True)
    parser.add_argument('--manifest-path', required=True)
    parser.add_argument('--vendor-dir', required=True)
    parser.add_argument('--target', required=True)
    parser.add_argument('--bin', required=True)
    parser.add_argument('--work-dir', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--depfile', required=True)
    parser.add_argument('--linker', required=True)
    parser.add_argument('--rustflag', action='append', default=[])
    parser.add_argument('--env', action='append', default=[],
                        help='KEY=VALUE set for the cargo invocation')
    parser.add_argument('cargo_args', nargs='*')
    args = parser.parse_args()

    work_dir = os.path.abspath(args.work_dir)
    target_dir = os.path.join(work_dir, 'target')
    env = dict((k, v) for k, v in os.environ.items()
               if not k.startswith('CARGO') and not k.startswith('RUST'))
    # Cargo splits CARGO_TARGET_<triple>_RUSTFLAGS at whitespace, so a flag
    # holding a path with a space would come apart.
    for flag in args.rustflag:
        if any(c.isspace() for c in flag):
            sys.exit('cargo_offline_build: rustflag %r holds whitespace '
                     '(a checkout path with a space?)' % flag)
    triple = cargo_env_triple(args.target)
    env.update({
        'CARGO_HOME': os.path.join(work_dir, 'cargo-home'),
        'CARGO_TARGET_DIR': target_dir,
        'RUSTC': os.path.abspath(args.rustc),
        'CARGO_TARGET_%s_LINKER' % triple: os.path.abspath(args.linker),
        'CARGO_TARGET_%s_RUSTFLAGS' % triple: ' '.join(args.rustflag),
    })
    for item in args.env:
        key, _, value = item.partition('=')
        env[key] = value

    vendor_dir = os.path.abspath(args.vendor_dir)
    cmd = [
        os.path.abspath(args.cargo), 'build',
        '--offline', '--locked', '--release', '--quiet',
        '--manifest-path', os.path.abspath(args.manifest_path),
        '--target', args.target,
        '--bin', args.bin,
        '--config', 'source.crates-io.replace-with="vendored-sources"',
        '--config', 'source.vendored-sources.directory="%s"' % vendor_dir,
    ] + args.cargo_args
    ret = subprocess.call(cmd, env=env)
    if ret != 0:
        return ret

    built = os.path.join(target_dir, args.target, 'release', args.bin)
    # A fresh mtime: when Cargo had nothing to rebuild, the binary it left
    # is older than the inputs that made ninja rerun this action.
    shutil.copy(built, args.output)
    write_depfile(built + '.d', args.output, args.depfile)
    return 0


if __name__ == '__main__':
    sys.exit(main())
