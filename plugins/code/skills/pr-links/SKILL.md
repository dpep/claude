---
name: pr-links
description: Link the code references in a PR description — files, classes, methods, `path:line`, RuboCop cops — to pinned permalinks, and JIRA tickets to their site, with the `pr_links` CLI, and configure or debug the hook that does it automatically after `gh pr create` / `gh pr edit`. Use for "link the references in this PR", "link the cops", "link the JIRA tickets", "turn auto-linking on/off" (everywhere, or for one org or repo), "why did my PR description change", "why wasn't this linked", "prime / refresh the cop cache", or when a hook reports references left to settle.
allowed-tools: Bash(pr_links *)
---

# pr_links

Finds the code references in a PR description and links each to a permalink
pinned at a commit. `pr_links --help` is the full reference.

```bash
pr_links widget#42                 # print the linked body; changes nothing
pr_links <pr-url> --apply          # edit the PR's description
gh pr create ... | pr_links --apply
pr_links --body draft.md --apply   # a draft, against the local checkout
pr_links widget#42 --json          # every ref: status, reason, candidates
```

It reads the code in a checkout of the PR's repo, on any branch: the current
directory, `-C DIR`, or else one it has seen before or `rq` has indexed (it says
which). If it knows of none, pass `-C DIR` once and it remembers. It never clones;
with no checkout on the machine, say so rather than cloning one for this. `--apply` on a PR is a
public edit, so run it on the user's own PRs, or when they ask.

## Settle what it leaves

It links only what it is sure of. For the rest (`--json` lists them):

- `ambiguous`: pick a candidate, or write the ref more precisely. A plain word
  (`price`) is never linked on its own; `price()` or `Item#price` is. Nor is a
  class that shares a core or gem name (`Set`); `Widget::Set` is.
- `unresolved`: `external` is a dependency, so link its source by hand at the
  version the lockfile resolves; `not_found`; `tool_missing` (install `trekr`
  for Ruby, `rq` for the rest, or upgrade what the reason names); `warming` (rerun); `fetch_failed` (a gem's cops
  could not be looked up).
- `existing_wrong` is fixed when it is sure; `existing_stale` is a sha the clone
  lacks; `existing_unpinned` is a branch link: pin it.
- `left_alone` says why (a path in plain text: backtick it).

Exit 0: nothing to review. 1: refs to review, or not applied. 2: an error. A
rerun on its own output changes nothing.

## Automatic linking

A hook runs after `gh pr create`, and after a `gh pr edit` that sets the body.
It works in the background, so its report arrives on a later turn. It gives up on
a PR after 5 minutes; for a huge repo, run `pr_links <pr-url>` yourself.

| `pr_links auto ...` | |
|---|---|
| `on` | link the PR and report what is left |
| `report` (default) | change nothing; say what could be linked |
| `off` | do nothing |

Add an owner or repo to set it there only: `pr_links auto off acme`,
`pr_links auto on acme/widget`. Repo beats owner beats default. `pr_links auto`
shows the settings, kept in `~/.config/pr_links/config.json`. Change them only
when the user asks: `on` lets every session edit their PRs.

## RuboCop cops

`Style/StringLiterals`, in backticks or prose, links to the cop's docs at the
version `Gemfile.lock` pins. A cop with no docs page for that version links to
its source at the release tag, and the repo's own cops link to its source.

Each gem version is indexed once and shared by every repo that uses it, so
projects on different versions sit side by side. It happens on first use;
`pr_links cops ~/code/widget ~/code/gadget` does it ahead of time, and
`--refresh` rebuilds (say, when docs for a new release have since appeared).
Gems from a private source are not looked up: that would send their names to
rubygems.org.

## JIRA tickets

`PROJ-123`, in backticks or prose, links when the repo is known to use project
`PROJ`; anything else of that shape (`UTF-8`) is left alone. It learns from ticket
URLs in each PR it applies to, and searches the repo's merged PRs once, at the
first key it does not know. Once it knows the site,
`acli` (if logged in there) supplies the site's other projects and checks that a
ticket exists. `pr_links jira` shows what it knows.

| `pr_links jira ...` | |
|---|---|
| `--refresh [--for acme/widget]` | read `acli`'s project list again, and that repo's merged PRs |
| `SITE PROJ --for acme/widget` | add a project |
| `SITE PROJ --for acme/widget --remove` | forget it for good; without `PROJ`, the whole site |

If a ticket was not linked (a project new to the repo, say), write its full URL once, or run
`pr_links jira acme.atlassian.net PROJ --for acme/widget`. `--for acme` covers all
of an owner's repos, public ones included, so ask before using it: the links
show the site's name.

## When something looks off

`pr_links log` lists recent runs, hook decisions ("auto is off", "no PR URL in
the command's output") and cop index builds (`building` when one starts, then
`built` or `failed`); `--json` adds the refs left to review and any error trace. Nothing logged for a PR means the hook never ran: the
command was not a `gh pr create` or body edit, or the plugin is not loaded.

Each run in the log ends with its time by step, slowest first:
`9.1s (trekr index 5.2, cop index 2.4, gh pr view 0.5, snapshot 0.3)`. The first
run on a commit or gem version is the slow one; later runs reuse its index. A
`snapshot` is a copy of a commit that no clean worktree has checked out. `--timeout SECONDS` caps a run: it exits 2, applies nothing and names
the step it stopped in. If that step was `gh pr edit`, check the PR, since the
edit may have landed.

## Setup

`pr_links` ships in this plugin's `bin/`, so it is on PATH inside Claude Code;
the plugin README covers other shells. It needs Ruby 2.6+ (stdlib only), and `gh`
for PRs. Without `trekr` and `rq` it still links file paths and cops, and
checks existing links.
