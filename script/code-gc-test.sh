#!/usr/bin/env bash
# Tests for plugins/code/bin/code-gc. Hermetic: builds throwaway repos and
# projects under a temp root, so nothing real is inspected or deleted.
set -uo pipefail

repo=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
gc="$repo/plugins/code/bin/code-gc"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
root="$tmp/code"

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
export GIT_CONFIG_GLOBAL=/dev/null

failures=0
check() { # name, haystack, needle
  if printf '%s' "$2" | grep -qF -- "$3"; then echo "ok   $1"
  else echo "FAIL $1: expected '$3' in:"; printf '%s\n' "$2" | sed 's/^/     /'; failures=$((failures + 1)); fi
}
refute() { # name, haystack, needle
  if printf '%s' "$2" | grep -qF -- "$3"; then echo "FAIL $1: unexpected '$3' in:"; printf '%s\n' "$2" | sed 's/^/     /'; failures=$((failures + 1))
  else echo "ok   $1"; fi
}
age() { find "$1" -exec touch -t 202001010000 {} +; }

# Rust crate with a build dir, plus a bare target/ that isn't Cargo's.
mkdir -p "$root/crate/target/debug" "$root/site/target"
touch "$root/crate/Cargo.toml" && echo binary >"$root/crate/target/debug/big"

# One stale JS project, one active Python project.
mkdir -p "$root/old-js/node_modules/pkg" "$root/live-py/venv/lib"
touch "$root/old-js/index.js" "$root/old-js/node_modules/pkg/x.js" "$root/live-py/app.py" "$root/live-py/venv/lib/y.py"
age "$root/old-js"
age "$root/live-py/venv"

# Git repo: merged branch, squash-merged branch in a worktree, unmerged branch.
g="$root/proj"
git init -q -b main "$g"
git -C "$g" commit -q --allow-empty -m init
git -C "$g" branch merged
git -C "$g" switch -q -c squashed
echo a >"$g/a" && git -C "$g" add a && git -C "$g" commit -q -m a
git -C "$g" switch -q main
git -C "$g" cherry-pick squashed >/dev/null
git -C "$g" branch wip
git -C "$g" worktree add -q "$g/.claude/worktrees/wip" wip
echo b >"$g/.claude/worktrees/wip/b" && git -C "$g/.claude/worktrees/wip" add b && git -C "$g/.claude/worktrees/wip" commit -q -m b
echo dirty >"$g/.claude/worktrees/wip/c"
git -C "$g" worktree add -q "$g/.claude/worktrees/sq" squashed

# An installed binary symlinked into a build dir dies with it.
mkdir -p "$tmp/bin" && ln -s "$root/crate/target/debug/big" "$tmp/bin/big"
export CODE_GC_BIN_DIRS="$tmp/bin"

out=$("$gc" rust --days 0 "$root")
check "rust: finds cargo target" "$out" "$root/crate/target"
check "rust: flags binaries linked into it" "$out" "$(printf 'relink\t%s' "$tmp/bin/big")"
refute "rust: ignores non-cargo target" "$out" "$root/site/target"
check "rust: prints total" "$out" "total"

out=$("$gc" deps "$root")
check "deps: finds stale project" "$out" "$root/old-js/node_modules"
refute "deps: keeps active project" "$out" "$root/live-py/venv"

out=$("$gc" deps --days 100000 "$root")
refute "deps: --days widens the window" "$out" "$root/old-js/node_modules"

out=$("$gc" worktrees "$root")
check "worktrees: unmerged + dirty counted" "$out" "$(printf '1\t1\twip\t')"
check "worktrees: cherry-picked reads as merged" "$out" "$(printf '0\t0\tsquashed\t')"
refute "worktrees: skips primary" "$out" "$(printf '\tmain\t')"

# A squash of several commits matches no patch in main, so only the PR shows it merged.
# This gh knows one PR: number 7, for branch many, holding commit $GH_COMMIT.
mkdir -p "$tmp/gh"
cat >"$tmp/gh/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in *"--head many --state merged"*"$GH_COMMIT"*) echo 7 ;; esac
EOF
chmod +x "$tmp/gh/gh"
path=$PATH
export PATH="$tmp/gh:$PATH"
many="$g/.claude/worktrees/many"
git -C "$g" worktree add -q -b many "$many" main
commit() { echo "$1" >"$many/$1" && git -C "$many" add "$1" && git -C "$many" commit -q -m "$1"; }
commit d && commit e
export GH_COMMIT=$(git -C "$g" rev-parse many)
git -C "$g" worktree add -q -b fresh "$g/.claude/worktrees/fresh" main

out=$("$gc" worktrees "$root")
check "worktrees: a merged PR reads as merged" "$out" "$(printf '0\t0\tmany\t')"
check "worktrees: other branches still count" "$out" "$(printf '1\t1\twip\t')"

export CODE_GC_MIN_FREE=0
hook() { (cd "$1" && "$gc" hook); }
silent() { # name, dir
  local out; out=$(hook "$2" 2>&1)
  if [ -z "$out" ]; then echo "ok   $1"; else echo "FAIL $1: $out"; failures=$((failures + 1)); fi
}
out=$(hook "$g")
check "hook: names a finished worktree" "$out" "branch many: "
check "hook: tells the user" "$out" '"systemMessage":"Worktrees whose PR has merged: many (#7).'
refute "hook: skips a new worktree" "$out" "fresh"
printf '%s' "$out" | python3 -m json.tool >/dev/null && echo "ok   hook: prints valid JSON" || { echo "FAIL hook: invalid JSON"; failures=$((failures + 1)); }
silent "hook: skips the worktree it runs in" "$many"
echo f >"$many/f"
silent "hook: skips a dirty worktree" "$g"
rm "$many/f"
git -C "$g" worktree lock "$many"
silent "hook: skips a locked worktree" "$g"
git -C "$g" worktree unlock "$many"
commit h
silent "hook: skips commits the PR doesn't hold" "$g"
silent "hook: silent outside a repo" "$tmp"
out=$(CODE_GC_MIN_FREE=99999999 hook "$tmp")
check "hook: warns when the disk is nearly full" "$out" "GB of disk is free"
export PATH=$path

out=$("$gc" branches "$root")
check "branches: lists merged" "$out" "  merged"
refute "branches: skips unmerged" "$out" "  wip"

out=$("$gc" rust --days 0 --dry-run --apply "$root")
[ -d "$root/crate/target" ] && echo "ok   --dry-run beats --apply" || { echo "FAIL --dry-run deleted"; failures=$((failures + 1)); }

# A bad --days would make every age check fail, and so everything look idle.
out=$("$gc" rust --days 7d --apply "$root" 2>&1)
[ $? -eq 2 ] && [ -d "$root/crate/target" ] && echo "ok   a bad --days deletes nothing" || { echo "FAIL bad --days"; failures=$((failures + 1)); }
check "a bad --days says so" "$out" "--days needs a whole number"

# --days keeps a target/ anything was built in recently.
mkdir -p "$root/idle-crate/target/debug" && touch "$root/idle-crate/Cargo.toml" "$root/idle-crate/target/debug/old"
age "$root/idle-crate/target"
check "rust: says a live crate is fresh" "$("$gc" rust --days 0 "$root")" "$(printf 'idle 0d\t%s' "$root/crate/target")"
out=$("$gc" rust "$root")
check "rust: lists an idle crate by default" "$out" "$root/idle-crate/target"
refute "rust: leaves out a live one by default" "$out" "$root/crate/target"
out=$("$gc" rust --days 7 --apply "$root")
[ ! -d "$root/idle-crate/target" ] && [ -d "$root/crate/target" ] && echo "ok   rust --days: only the idle one goes" || { echo "FAIL rust --days"; failures=$((failures + 1)); }
check "rust --days --apply: names what it deleted" "$(printf '%s' "$out" | grep '^deleted')" "$root/idle-crate/target"
check "rust --days --apply: says how long it was idle" "$out" "d	$root/idle-crate/target"
refute "rust --days --apply: doesn't name what it kept" "$out" "$root/crate/target"
check "rust --days --apply: totals what it freed" "$out" "freed"
refute "rust --days: leaves a live crate's installed link" "$out" "copied"

"$gc" rust --days 0 "$root" >/dev/null
[ -d "$root/crate/target" ] && echo "ok   dry run deletes nothing" || { echo "FAIL dry run deleted"; failures=$((failures + 1)); }

out=$("$gc" rust --days 0 --apply "$root")
[ ! -d "$root/crate/target" ] && [ -d "$root/site/target" ] && echo "ok   rust --apply" || { echo "FAIL rust --apply"; failures=$((failures + 1)); }
[ ! -L "$tmp/bin/big" ] && [ "$(cat "$tmp/bin/big" 2>/dev/null)" = binary ] && echo "ok   rust --apply: linked binary survives as a copy" || { echo "FAIL linked binary broken"; failures=$((failures + 1)); }
check "rust --apply: says it copied" "$out" "$(printf 'copied\t%s' "$tmp/bin/big")"

"$gc" deps --apply "$root" >/dev/null
[ ! -d "$root/old-js/node_modules" ] && [ -d "$root/live-py/venv" ] && echo "ok   deps --apply" || { echo "FAIL deps --apply"; failures=$((failures + 1)); }

"$gc" branches --apply "$root" >/dev/null
branches=$(git -C "$g" branch --format='%(refname:short)')
refute "branches --apply: deletes merged" "$branches" "merged"
check "branches --apply: keeps unmerged" "$branches" "wip"

# Claude session scratch: an idle session's build cache and big DB go; notes,
# small DBs, a DB inside the cache (listed once), and a live session stay.
sc="$tmp/scratch"
idle="$sc/proj/idle/scratchpad" live="$sc/proj/live/scratchpad"
mkdir -p "$idle/lane-target/debug" "$idle/notes" "$live/target"
touch "$idle/lane-target/CACHEDIR.TAG" "$live/target/CACHEDIR.TAG"
big() { dd if=/dev/zero of="$1" bs=1 count=0 seek=53477376 2>/dev/null; }
big "$idle/index.db" && big "$idle/lane-target/debug/cached.db"
echo small >"$idle/small.db" && echo keep >"$idle/notes/FOLLOWUPS.md"
age "$sc/proj/idle"
export CODE_GC_SCRATCH="$sc"

out=$("$gc" scratch)
check "scratch: finds idle build cache" "$out" "$idle/lane-target"
check "scratch: finds big DB" "$out" "$idle/index.db"
check "scratch: says why a cache is listed" "$out" "build cache, session idle "
check "scratch: says why a DB is listed" "$out" "database, session idle "
refute "scratch: lists a DB inside a cache once" "$out" "cached.db"
refute "scratch: skips small DB" "$out" "small.db"
refute "scratch: skips live session" "$out" "$live"

out=$("$gc" scratch --apply)
check "scratch --apply: names what it deleted" "$(printf '%s' "$out" | grep '^deleted')" "$idle/index.db"
[ ! -e "$idle/lane-target" ] && [ ! -e "$idle/index.db" ] && [ -f "$idle/small.db" ] && [ -f "$idle/notes/FOLLOWUPS.md" ] && [ -d "$live/target" ] \
  && echo "ok   scratch --apply" || { echo "FAIL scratch --apply"; failures=$((failures + 1)); }

# Editor extensions: only versions marked obsolete and no longer registered go, and none
# of them while the editor runs. Cached downloads go either way.
ext="$tmp/ext" support="$tmp/support" app="$tmp/Fake Editor.app/Contents/MacOS"
mkdir -p "$ext/a.b-1.0.0" "$ext/a.b-1.1.0" "$ext/c.d-2.0.0" "$ext/e.f-3.0.0" "$support/CachedExtensionVSIXs" "$app"
echo '{"a.b-1.0.0":true,"c.d-2.0.0":true,"gone-1.0.0":true,"..":true}' >"$ext/.obsolete"
echo '[{"relativeLocation":"a.b-1.1.0"},{"relativeLocation":"c.d-2.0.0"}]' >"$ext/extensions.json"
export CODE_GC_EDITORS="Fake Editor|$ext|$support"

out=$("$gc" editors)
check "editors: finds a replaced version" "$out" "$ext/a.b-1.0.0"
refute "editors: keeps the current version" "$out" "a.b-1.1.0"
refute "editors: keeps a registered version marked obsolete" "$out" "c.d-2.0.0"
refute "editors: keeps one it can't place" "$out" "e.f-3.0.0"
refute "editors: skips one already gone" "$out" "gone-1.0.0"
check "editors: finds cached downloads" "$out" "$support/CachedExtensionVSIXs"

(exec -a "$app/fake" sleep 60) & editor=$!
sleep 0.2
out=$("$gc" editors --apply 2>&1)
check "editors --apply: says the editor is running" "$out" "Fake Editor is running"
[ -d "$ext/a.b-1.0.0" ] && [ ! -e "$support/CachedExtensionVSIXs" ] && echo "ok   editors --apply: running editor keeps its extensions" || { echo "FAIL editors --apply while running"; failures=$((failures + 1)); }
kill $editor; wait $editor 2>/dev/null
(exec -a "$tmp/.vscode-test/Fake Editor.app/Contents/MacOS/fake" sleep 60) & editor=$!
sleep 0.2
out=$("$gc" editors --apply 2>&1)
refute "editors --apply: a closed editor, or a test copy, isn't running" "$out" "is running"
kill $editor; wait $editor 2>/dev/null
[ ! -e "$ext/a.b-1.0.0" ] && [ -d "$ext/a.b-1.1.0" ] && [ -d "$ext/c.d-2.0.0" ] && [ -d "$ext/e.f-3.0.0" ] && echo "ok   editors --apply" || { echo "FAIL editors --apply"; failures=$((failures + 1)); }

# Caches and big, in a home of their own.
home="$tmp/home"
mkdir -p "$home/Library/Caches/"{Yarn,com.example.app.ShipIt,com.example.app} "$home/.cache/uv" "$home/.cache/models" "$home/code"
out=$(HOME="$home" "$gc" caches)
check "caches: finds a package cache" "$out" "$home/.cache/uv"
check "caches: finds an app updater" "$out" "com.example.app.ShipIt"
refute "caches: leaves caches it doesn't know" "$out" ".cache/models"
HOME="$home" "$gc" caches --apply >/dev/null
mkdir -p "$home/Library/Caches/Yarn/stuck" && touch "$home/Library/Caches/Yarn/stuck/f" && chmod 500 "$home/Library/Caches/Yarn/stuck"
out=$(HOME="$home" "$gc" caches --apply 2>/dev/null)
[ $? -eq 1 ] && echo "ok   --apply fails when something won't go" || { echo "FAIL --apply exit status"; failures=$((failures + 1)); }
check "--apply: names what it couldn't delete" "$out" "failed"
chmod 700 "$home/Library/Caches/Yarn/stuck"; HOME="$home" "$gc" caches --apply >/dev/null
[ ! -e "$home/Library/Caches/Yarn" ] && [ -d "$home/.cache/models" ] && [ -d "$home/Library/Caches/com.example.app" ] && echo "ok   caches --apply" || { echo "FAIL caches --apply"; failures=$((failures + 1)); }
out=$(HOME="$home" "$gc" big --min 0)
check "big: lists what no command knows" "$out" "$home/.cache/models"
check "big: --min hides small dirs" "x$(HOME="$home" "$gc" big)x" "xx"

out=$(HOME="$home" "$gc" survey "$root")
for row in 'rust targets (any age)' 'stale deps (30d)' 'linked worktrees' 'old editor extensions' 'download caches' 'claude scratch (idle 1d)'; do
  check "survey: $row" "$out" "$row"
done

out=$("$gc" bogus 2>&1); code=$?
[ $code -eq 2 ] && echo "ok   unknown command exits 2" || { echo "FAIL unknown command exit $code"; failures=$((failures + 1)); }

echo
[ $failures -eq 0 ] && echo "all passed" || { echo "$failures failed"; exit 1; }
