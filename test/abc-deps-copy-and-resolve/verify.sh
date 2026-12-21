#!/usr/bin/env bash
# The copies are discarded: the tree is not modified.
set -euo pipefail
[[ ! -e "$REPO/gen" ]] || { echo "    gen/ was created" >&2; exit 1; }
