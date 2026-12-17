#!/usr/bin/env bash
# Run pr_links's suite (plugins/code/bin/pr_links): offline, with git and Ruby alone.
#
# --live runs test/pr_links/live instead: real PRs and the real trekr and rq. Its repos are
# cloned into ~/.cache/pr_links-test on the first run. Its expected output tracks trekr's main
# branch, which can be ahead of the released binary: point PR_LINKS_TREKR at a build of it.
#
# Other arguments go to minitest, as in: -n /hook/
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="$ROOT/test/pr_links"
if [ "${1:-}" = "--live" ]; then
  shift
  DIR="$DIR/live"
  export PR_LINKS_LIVE=1
fi

# Ruby's own warnings: unused variables, shadowing, unreachable code.
for f in "$ROOT"/plugins/code/bin/pr_links "$ROOT"/plugins/code/lib/pr_links.rb "$ROOT"/plugins/code/lib/pr_links/*.rb; do
  out="$(ruby -wc "$f" 2>&1)" || { printf '%s\n' "$out" >&2; exit 1; }
  # Ruby's own libraries can warn too.
  if grep -F "$f:" <<<"$out" >&2; then exit 1; fi
done

exec ruby -e 'dir = ARGV.shift; Dir["#{dir}/test_*.rb"].sort.each { |f| require f }' -- "$DIR" "$@"
