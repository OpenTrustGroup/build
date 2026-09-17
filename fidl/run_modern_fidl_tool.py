#!/usr/bin/env python3
# Copyright 2026 Open Trust Group. All rights reserved.
#
# Runs a vendored modern FIDL host tool (fidlc / fidlgen_rust) from a GN
# action. GN actions must invoke a script, so this thin wrapper execs the
# prebuilt binary under //buildtools/linux-x64/fidl-modern with the remaining
# arguments (which may include a `@response_file` that fidlc expands itself).

import subprocess
import sys


def main():
    if "--" not in sys.argv:
        sys.stderr.write("usage: run_modern_fidl_tool.py --tool PATH -- ARGS\n")
        return 1
    split = sys.argv.index("--")
    head = sys.argv[1:split]
    tool_args = sys.argv[split + 1:]
    tool = None
    it = iter(head)
    for a in it:
        if a == "--tool":
            tool = next(it)
    if not tool:
        sys.stderr.write("run_modern_fidl_tool.py: missing --tool\n")
        return 1
    return subprocess.call([tool] + tool_args)


if __name__ == "__main__":
    sys.exit(main())
