---
name: gc
description: Clean up after finished work — the current project's stale branches and worktrees first, then disk space across a machine full of code checkouts, from Rust target/ dirs, stale node_modules and virtualenvs, abandoned agent worktrees and Claude session scratch to old VS Code / Cursor extension versions and package-manager / app-updater caches. Use for "clean up this repo", "remove old branches / worktrees", "free up disk space", "my disk is full", "clean up old builds", "what's bloating my code dir", "why is VS Code using so much disk", "delete old editor extensions", or a periodic sweep. Drives the `code-gc` script; per-repo git judgement calls hand off to the git skill's optimize subskill.
---

# gc

Most of the bytes in a code directory are *regenerable*: build output,
installed dependencies, caches. Those go after a single yes. The few things that
hold real work — worktrees and branches — get checked first.

`code-gc` does the finding. It is read-only unless given `--apply`, which prints
each path as it deletes it and exits 1 if any wouldn't go. `--dry-run` spells out
the default, and beats `--apply`.

```
code-gc survey    [--days N] [ROOT...]      one total per category, biggest first
code-gc rust      [--days N] [--apply] [ROOT...]
                                            Rust target/ dirs (Cargo.toml beside them) not
                                            built in for N days (default 7; 0 for all)
code-gc deps      [--days N] [--apply] [ROOT...]
                                            node_modules / venv / .venv in projects
                                            with no source edit in N days (default 30)
code-gc worktrees [ROOT...]                 linked worktrees: size, unmerged, dirty, branch
code-gc branches  [--apply] [ROOT...]       branches merged into the main branch
code-gc editors   [--apply]                 replaced VS Code / Cursor extension versions, and
                                            cached extension downloads
code-gc caches    [--apply]                 package-manager, Go build and app-updater caches
code-gc big       [--min GB] [ROOT...]      report only: big dotdirs, caches and app data in
                                            your home (default 1 GB and up)
code-gc scratch   [--days N] [--apply]      Claude session scratch idle N days (default 1):
                                            build caches and SQLite files over 50 MB
```

ROOT defaults to `.`; pass the directory your checkouts live under (e.g. `~/code`).

## 1. This project first

Start with the repo you're in, whatever the request covers: its worktrees and
branches are what the session just finished with, and you know which are done.

```bash
git fetch --prune && git worktree prune
code-gc worktrees                 # both default to the current repo
code-gc branches
git branch -vv                    # [gone]: merged or deleted upstream
git stash list
du -sh .[!.]* * | sort -rh | head # build output and test caches
```

A VS Code extension's `.vscode-test/` keeps every VS Code it ever tested in,
nearly 1 GB each; only the newest is needed.

In a Rust project you're still working in, `cargo clean --workspace` drops its own
output, old versions included, and keeps the compiled dependencies. `code-gc rust`
removes the whole `target/`, so it lists only projects idle 7 days;
`--days 0` lists them all.

Classify what they list with the rules below, show what would go, and remove it
after one yes. Name each stash and each branch that exists only here, and ask.

Then go on to the whole machine if the user asked for that (`full`, "my disk is
full") or is short of space. Otherwise say what `code-gc survey` found and offer.

### Worktrees

`unmerged` counts commits whose *patch* is not in main (`git cherry`), so a
cherry-picked branch reads 0 even though `--merged` would miss it. A branch
whose merged PR holds its last commit also reads 0, which covers squash merges.
That needs `gh`; without it, a squash of several commits reads as unmerged. A
worktree nobody has committed to yet reads 0 too, so check it isn't new. `?`
means a detached worktree, or a repo with no main branch to compare with.

| unmerged | dirty | Action |
| --- | --- | --- |
| 0 | 0 | remove: `git -C <repo> worktree remove <path>`, then `git branch -D <branch>` |
| > 0 or `?` | any | keep, and ask the user; its `target/` can still go |
| any | > 0 | same |

A locked worktree needs `git worktree remove -f -f`; only do that once it
classifies as 0/0. For a repo that needs the full PR-aware treatment (open vs
closed-unmerged PRs, remote containment), use the git skill's
[optimize](../git/optimize.md) subskill, steps 5–6.

A SessionStart hook (`code-gc hook`) names the current repo's worktrees whose PR
has merged, and says when under 20 GB of disk is free. It never deletes.

### Branches

`code-gc branches --apply` uses `git branch -d`, which also refuses a branch with
commits its own upstream lacks (or `HEAD`, if it has no upstream), or one checked
out in a worktree. Those errors are git being careful, not failures.
Squash-merged branches do not show up here; the optimize subskill finds those
through their PRs.

## 2. Measure the machine

```bash
df -h /System/Volumes/Data      # macOS; `df -h /` elsewhere
code-gc survey <root>
code-gc big <root>
```

Say where the bytes are before deleting anything. The usual culprits:

- **Rust `target/` dirs**: a single crate's can reach 10 GB+. One inside a
  linked worktree counts in both survey rows.
- **Claude session scratch** (`/tmp/claude-<uid>`), after multi-agent work:
  lanes build into their own target dirs and copy data there. One sweep found
  160 GB there against 38 GB under `~/code`.
- **Editor extensions**: the editor can fail to delete versions it replaced.
  One often-updated extension had left 24 old copies, 25 GB.

`survey` has no row for `branches` or `big`. `big` also lists dirs that `editors`
and `caches` partly cover. For the rest, name them and ask: a dir isn't
disposable just because it sits in `~/.cache`.

**Disk at zero?** Claude Code can't capture a command's output, so no command
runs at all. Hand the user the `code-gc … --apply` lines to run in another
terminal, then carry on once there's room.

## 3. Regenerable — delete after one confirmation

Present the list with sizes, get a single yes, then apply.

| What | Find | Reclaim |
| --- | --- | --- |
| Rust build output | `code-gc rust <root>` | `code-gc rust --apply <root>` |
| Stale dependencies | `code-gc deps <root>` | `code-gc deps --apply <root>` |
| Claude session scratch | `code-gc scratch` | `code-gc scratch --apply` |
| Old editor extensions | `code-gc editors` | `code-gc editors --apply` |
| Package and updater caches | `code-gc caches` | `code-gc caches --apply` |
| Old Homebrew versions | `brew cleanup -n` | `brew cleanup --prune=all -s` |

- `rust` only matches a `target/` with a `Cargo.toml` beside it, so a Maven
  or unrelated `target/` is never touched. The cost of deleting is one rebuild.
- **`relink` lines are tools installed as a symlink into `target/release/`**
  (a `make install` that runs `ln -s`). Deleting the target would break them
  mid-session, hooks and status line included, so `--apply` first swaps each
  link for a copy of its binary (`copied` lines). Afterwards rerun that repo's
  install to get the link back. A `relink … could not copy` line is a tool that
  is now broken: rebuild it right away.
- `deps` treats a project as live if *any* source file changed within
  `--days`, so a project in active use keeps its `node_modules`.
- `scratch` skips any session with a file changed in the last `--days`, so a
  running agent keeps its build. A build cache is any dir holding
  `CACHEDIR.TAG` (Cargo writes one into every target dir, wherever
  `CARGO_TARGET_DIR` puts it). Logs, briefs and notes stay.
- `editors` lists only versions the editor itself marked obsolete and no longer
  registers. An open window may still load files from one, so `--apply` keeps
  them while that editor is running; ask the user to quit it. The check works
  on macOS only: elsewhere, have the user quit the editor before `--apply`.
  Cached downloads go either way.
- `caches` includes app-updater dirs (`*ShipIt*`, `*updater*`), which hold
  downloaded app updates.
- Leave `~/.cargo/registry` unless space is desperate — every crate re-downloads.

## 4. Other repos' worktrees and branches

```bash
code-gc worktrees <root>
code-gc branches <root>
```

The rules in step 1 hold, with more care: another session may be working in one.

## 5. Report

End with before/after free space and what was kept on purpose — worktrees with
unmerged work, branches git refused — so the user can decide on those.
