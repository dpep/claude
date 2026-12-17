#!/usr/bin/env bash
# `make install-pr_links`, linked from a checkout and copied from a clone that will be replaced.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset MAKEFLAGS MAKELEVEL

for volatile in "" 1 1 ""; do
  make -s -C "$ROOT" install-pr_links VOLATILE="$volatile" CLAUDE_BIN_DIR="$TMP/bin" >/dev/null
  (cd / && "$TMP/bin/pr_links" --help >/dev/null) || { echo "FAIL: pr_links does not run, VOLATILE='$volatile'"; exit 1; }
  if [ -n "$volatile" ] && [[ "$(readlink "$TMP/bin/pr_links")" == "$ROOT"* ]]; then
    echo "FAIL: a copy points into the clone"; exit 1
  fi
done
echo "install: ok"
