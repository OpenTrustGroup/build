#!/usr/bin/env python
# Copyright 2026 The Fuchsia Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

from __future__ import print_function

import argparse
import os
import subprocess
import sys


def rustc_version_value(output, key):
    prefix = key + ': '
    for line in output.splitlines():
        if line.startswith(prefix):
            return line[len(prefix):]
    return None


def verify_rustc(args):
    if not args.expected_release and not args.expected_commit_hash:
        return 0

    try:
        output = subprocess.check_output(
            [args.rustc, '--version', '--verbose'])
    except OSError as error:
        sys.stderr.write('failed to run %s: %s\n' % (args.rustc, error))
        return 1
    except subprocess.CalledProcessError as error:
        sys.stderr.write('%s --version --verbose failed: %s\n' %
                         (args.rustc, error))
        return 1

    if not isinstance(output, str):
        output = output.decode('utf-8')

    release = rustc_version_value(output, 'release')
    if args.expected_release and release != args.expected_release:
        sys.stderr.write('rustc release mismatch: expected %s, got %s\n' %
                         (args.expected_release, release))
        return 1

    commit_hash = rustc_version_value(output, 'commit-hash')
    if (args.expected_commit_hash and
            commit_hash != args.expected_commit_hash):
        sys.stderr.write('rustc commit mismatch: expected %s, got %s\n' %
                         (args.expected_commit_hash, commit_hash))
        return 1

    return 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--rustc', required=True)
    parser.add_argument('--expected-release')
    parser.add_argument('--expected-commit-hash')
    parser.add_argument('--crate-name', required=True)
    parser.add_argument('--crate-type', required=True)
    parser.add_argument('--emit')
    parser.add_argument('--test', action='store_true')
    parser.add_argument('--edition', required=True)
    parser.add_argument('--out', required=True)
    parser.add_argument('--root', required=True)
    parser.add_argument('--extern', dest='externs', action='append', default=[])
    parser.add_argument('--search-path', dest='search_paths', action='append', default=[])
    parser.add_argument('--cfg', dest='cfgs', action='append', default=[])
    parser.add_argument('--target')
    parser.add_argument('--rustflag', dest='rustflags', action='append', default=[])
    parser.add_argument('--rustenv', dest='rustenv', action='append', default=[])
    parser.add_argument('--link-arg', dest='link_args', action='append', default=[])
    parser.add_argument('sources', nargs=argparse.REMAINDER)
    args = parser.parse_args()

    sources = args.sources
    if sources and sources[0] == '--':
        sources = sources[1:]

    verified = verify_rustc(args)
    if verified != 0:
        return verified

    output_dir = os.path.dirname(args.out)
    if output_dir and not os.path.isdir(output_dir):
        os.makedirs(output_dir)

    command = [
        args.rustc,
        '--crate-name',
        args.crate_name,
        '--edition=' + args.edition,
        args.root,
        '-o',
        args.out,
    ]

    if args.test:
        command.append('--test')
    else:
        command.extend(['--crate-type', args.crate_type])

    if args.emit:
        command.append('--emit=' + args.emit)

    if args.target:
        command.extend(['--target', args.target])

    for cfg in args.cfgs:
        command.extend(['--cfg', cfg])

    for extern in args.externs:
        command.extend(['--extern', extern])

    for search_path in args.search_paths:
        command.extend(['-L', search_path])

    command.extend(args.rustflags)

    for link_arg in args.link_args:
        command.append('-Clink-arg=' + link_arg)

    env = os.environ.copy()
    for entry in args.rustenv:
        key, separator, value = entry.partition('=')
        if not separator:
            sys.stderr.write('invalid rustenv entry: %s\n' % entry)
            return 1
        env[key] = value

    return subprocess.call(command, env=env)


if __name__ == '__main__':
    sys.exit(main())
