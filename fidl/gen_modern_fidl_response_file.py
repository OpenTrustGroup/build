#!/usr/bin/env python3
# Copyright 2026 Open Trust Group. All rights reserved.
#
# Ported from upstream //build/fidl/gen_response_file.py, trimmed to the
# Rust-only modern FIDL path (no C client/header/server or coding tables).
# Builds the fidlc response file and the transitive .libraries file used by
# dependent modern_fidl() libraries.

import argparse
import os
import sys


def read_libraries(libraries_path):
    with open(libraries_path) as f:
        return [l.rstrip("\n") for l in f.readlines()]


def write_libraries(libraries_path, libraries):
    directory = os.path.dirname(libraries_path)
    if directory and not os.path.exists(directory):
        os.makedirs(directory)
    with open(libraries_path, "w+") as f:
        for library in libraries:
            f.write(library)
            f.write("\n")


def main():
    parser = argparse.ArgumentParser(
        description="Generate response file for the modern FIDL frontend")
    parser.add_argument("--out-response-file", required=True)
    parser.add_argument("--out-libraries", required=True)
    parser.add_argument("--json", help="Path of the JSON IR to generate")
    parser.add_argument("--name", help="The FIDL library name")
    parser.add_argument("--depfile", help="Path of the depfile to generate")
    parser.add_argument("--sources", nargs="*", help="FIDL source files")
    parser.add_argument(
        "--dep-libraries", nargs="*", help="Dependent .libraries files")
    parser.add_argument(
        "--experimental-flag", action="append", help="fidlc experimental flags")
    args = parser.parse_args()

    # Each .libraries line is the space-joined source files of one library.
    # Dependencies come first (transitively), then this library's own sources.
    target_libraries = []
    for dep_libraries_path in args.dep_libraries or []:
        for library in read_libraries(dep_libraries_path):
            if library not in target_libraries:
                target_libraries.append(library)
    target_libraries.append(" ".join(sorted(args.sources)))
    write_libraries(args.out_libraries, target_libraries)

    response_file = ["--experimental new_syntax_only"]
    if args.json:
        response_file.append("--json %s" % args.json)
    if args.name:
        response_file.append("--name %s" % args.name)
    if args.depfile:
        response_file.append("--depfile %s" % args.depfile)
    for flag in args.experimental_flag or []:
        response_file.append("--experimental %s" % flag)
    response_file.extend(
        ["--files %s" % library for library in target_libraries])

    with open(args.out_response_file, "w+") as f:
        f.write(" ".join(response_file))
        f.write("\n")


if __name__ == "__main__":
    sys.exit(main())
