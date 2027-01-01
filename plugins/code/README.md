# code

Programming workflow & code-navigation skills. The `rq` and `gqls` skills drive companion CLIs; `find-gem`, `code-gc` and `pr_links` ship as scripts.

## Install

```
/plugin marketplace add dpep/claude
/plugin install code@dpep
```

## Skills

- **git** — branching, commits, rebasing, repo optimization. Subskill: `optimize` (pack consolidation, worktree + branch cleanup, fetch refspec narrowing). Reference: `worktrees` (multi-agent coordination, load on demand).
- **pull-requests** — open PRs as drafts, write titles and descriptions, link
  every code reference to a pinned permalink, update with upstream without
  dismissing approvals, and reply to review comments. Links through
  `pr-links`.
- **pr-links** — link the code references in a PR description (files, names,
  `path:line`, RuboCop cops) to pinned permalinks, and JIRA tickets to their site. Drives `pr_links`, a Ruby
  (stdlib-only) script in `bin/`, with its code in `lib/pr_links/`, that resolves names with `trekr` (Ruby) or `rq`
  (other languages) when they are installed. A hook runs it after `gh pr create`
  and after a `gh pr edit` that sets the body. By default it only reports;
  `pr_links auto on` lets it edit your PRs, everywhere or for one owner or repo,
  and `pr_links auto off` silences it. Its suite: `make test-pr_links` (offline, in `make check`) and `make test-pr_links-live` (real PRs, before a release).
- **rq** — find where a symbol is defined via the `rq` CLI; ranks the most-likely
  definition first (prefer over grep/rg for "where is X defined"). Includes
  binary install/update guidance (`brew install dpep/tools/rq`).
- **find-gem** — locate an installed Ruby *gem's* source and search inside it
  (`find-gem <gem> [rg pattern]`), bundle-aware, with `-j/--json` and
  `-J/--ndjson` like the other CLIs. A bash script shipped in this
  plugin's `bin/` (on PATH inside Claude Code sessions); `make install` at the
  repo root links it into `~/.claude/bin` for regular shells.
- **gc** — clean up after finished work: this repo's stale branches and worktrees
  first, then disk across every checkout under a directory: Rust
  `target/` dirs, stale `node_modules`/virtualenvs, finished agent worktrees and
  merged branches. Beyond the checkouts: Claude session scratch, old VS Code /
  Cursor extensions, and package/updater caches. Drives `code-gc`, a bash script
  in `bin/` that only reports unless given `--apply`. At session start, a hook
  names worktrees whose PR has merged and warns when the disk is nearly full.
- **observability** — dig through production telemetry (traces, logs, metrics,
  continuous profiles, Datadog) for evidence for or against a hypothesis, or,
  when the evidence doesn't exist, name the instrumentation that would produce
  it. Org-specific knowledge (services, dashboards, saved queries, gotchas)
  stays out of the skill, in a private notes doc at `~/.claude/docs/observability.md`
  that the skill creates from a template and adds to as it learns.

Will grow to cover review, testing, and language-specific patterns.

## Conventions

These are *my* conventions, shipped so my Claude has the same workflow on every machine. If you install this for yourself, adapt the personal bits — branch prefix (`dpep/`), repo root (`~/code/`) — to match your setup.

## Development

See the repo-level [CLAUDE.md](../../CLAUDE.md).

## Tools these skills drive

Several skills call a CLI. A missing one doesn't fail loudly — Claude reads the
skill, the command isn't found, and it falls back to grep — so a SessionStart
hook reports which are absent and how to get each:

| tool | install |
|---|---|
| `rq` | `brew install dpep/tools/rq` (or `cargo install reference-query`) |
| `gqls` | `brew install dpep/tools/gqls` (or `cargo install gqls-cli`) |
| `find-skill` | `make -C ~/.claude/plugins/marketplaces/dpep install` |
| `find-gem` | ships in `bin/` here — the same `make install` symlinks it |
| `code-gc` | ships in `bin/` here — the same `make install` symlinks it |
| `pr_links` | ships in `bin/` here — the same `make install` symlinks it; resolves names with `trekr` (`brew install dpep/tools/trekr`) and `rq` when present |

The hook is quiet when everything resolves, and speaks up out loud only when
*nothing* does — a fresh install you probably meant to finish. If some tools
are present and others aren't, it tells Claude and stays silent to you: these
skills ship together and you may only want one of them.
