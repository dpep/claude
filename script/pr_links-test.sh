#!/usr/bin/env bash
# Run pr_links's suite (plugins/code/bin/pr_links). Gold cases clone their public
# repos into ~/.cache/pr_links-test on first run, offline after that.
# Their expected output tracks trekr's main branch, which can be ahead of the
# released binary: point PR_LINKS_TREKR at a build of it.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec ruby -e 'Dir["'"$ROOT"'/test/pr_links/test_*.rb"].sort.each { |f| require f }' -- "$@"
