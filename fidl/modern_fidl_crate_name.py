#!/usr/bin/env python3
# Copyright 2026 Open Trust Group. All rights reserved.
#
# Prints the Rust crate name for a FIDL library: "fidl_" + the library name
# with dots replaced by underscores (e.g. fuchsia.io -> fidl_fuchsia_io).
# Used via exec_script() in //build/fidl/modern_fidl.gni because the 2018 gn
# (v549249) predates the string_replace() builtin.

import sys

name = sys.argv[1] if len(sys.argv) > 1 else ""
sys.stdout.write("fidl_" + name.replace(".", "_"))
