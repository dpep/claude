---
name: pull-requests
description: Open, describe, update, and merge GitHub pull requests — open as a draft and mark ready on green CI, write a short title and a description that links every code reference to a pinned permalink, self-review against a quality checklist, read CONTRIBUTING, the AI policy, and any CLA before contributing to a repo you don't own, update with upstream without dismissing approvals, reply to review comments, and merge a stacked PR's base without closing the child. Drives `pr_links`, which finds and links the code references in a PR body. Use for "open a PR", "create a draft PR", "mark ready for review", "PR title", "write the PR description", "link the references", "add permalinks", "update the PR", "update branch", "rebase the PR", "keep the approvals", "respond to review comments", "address the feedback", "stacked PR", "retarget the PR", "contribute upstream", or a PR to a repo or fork you don't own. Branching, commits, and rebasing a branch with no PR are the git skill.
allowed-tools: Bash(gh *), Bash(git *), Bash(pr_links *)
---

# Pull requests

Check, open, describe, update, and merge GitHub PRs. Needs `gh`, authenticated.
Branching, commits, and rebasing a branch with no PR live in the `git` skill.

## Before opening: the change

- **Small and focused beats complete.** Smaller PRs get reviewed sooner and
  more carefully. On a repo you don't own, go further: see
  [Contributing upstream](#contributing-upstream).
- Change behavior *or* structure, not both at once.
- Handle similar cases the same way, and match the codebase's existing
  conventions unless the deviation is intentional.
- Prefer standard patterns over custom implementations.
- Avoid duplication; reuse or extract a helper.
- Limit hardcoded values: use a constant, config, or a dynamic lookup.
- Question necessity: remove dead code and unnecessary abstractions. When
  deleting code, hunt the orphans it leaves: unused translation keys,
  unreachable methods, constants nobody references.
- Test quality over quantity: don't test one thing twice; spend the effort on
  edge cases and error handling.
- Keep test descriptions simple and resilient ("raises an error", not "raises
  SpecificError").

## Open a draft

On a repo you don't own, read [Contributing upstream](#contributing-upstream)
before preparing the PR.

1. **Check where a new branch's first push goes.** With
   `push.default=upstream`, a branch cut from `main` inherits `origin/main` as
   its upstream, so `git push -u origin feature` pushes to `main` and skips the
   PR's CI. Check `git config push.default`, or push with an explicit refspec:
   `git push -u origin HEAD:refs/heads/feature`.
2. **Have a scribe draft the title and description** (a writing-focused
   reviewer or agent). Hand it the diff, the goal, and the evidence, and let it
   write; at minimum, have it review and polish yours before you open the PR
   or mark it ready. See [Title](#title) and [Description](#description).
3. **Open as a draft**, most of all on repos you don't own. Write the body to a
   scratch file, e.g. `/tmp/pr-<branch>.md`, never inline: inline bodies hit
   shell quoting.

   ```bash
   gh pr create --draft --body-file /tmp/pr-<branch>.md
   gh pr edit <num> --body-file /tmp/pr-<branch>.md
   ```

4. **Mark it ready once CI is green** (`gh pr ready <num>`). A PR isn't ready
   for review before that.
5. Share the PR URL as a link.

## Title

- Aim for 2–4 words. GitHub truncates around 70 characters, but a short title
  is read, not skimmed.
- Prefix with the ticket key when there is one: `[PROJ-123] Fix validation`.
  The key doesn't count toward the words.
- Say what changed, not how.
  - Good: "Fix flaky onboarding spec", "Cache plan lookups".
  - Bad: "Replace sleep 0.1 with proper Capybara wait in onboarding spec",
    "Update PlanService to memoize results".
- A simplification PR leads with 🎯 and the word "Simplify":
  "🎯 Simplify retry config".

## Description

Use `.github/pull_request_template.md` when the repo has one, and fit this
shape into it. Otherwise, in this order:

1. **Goal:** what the PR sets out to accomplish.
2. **Why:** why the change is warranted or valuable.
3. **Impact:** the intended or estimated effect, e.g. the expected latency
   win for a performance change. Link the evidence in the project's
   observability tool (a Datadog dashboard or query), or say how to validate
   the hypothesis in production later.
4. **How to verify:** what a reviewer runs or checks.

For a refactor or other structure-only change, say so explicitly: "No behavior
changes." Keep the description as small and focused as the change, and link
every reference (see below). No AI-attribution footer ("Generated with …")
unless the repo's AI policy asks for disclosure.

## Link every reference

Link the resources that help a reviewer, or a later reader of the history, and
do it in the same pass as the prose. A bare name reads fine, but the reviewer
can't jump to it, and links promised for later don't get added.

| Reference | Link as |
|-----------|---------|
| Method / class / file | `https://github.com/<org>/<repo>/blob/<short_sha>/<path>#L<line>` |
| Test shared context or example | its definition file |
| Ticket | your tracker's issue URL |
| PR | `https://github.com/<org>/<repo>/pull/<number>` |
| GitHub user | `@<handle>`, which notifies that person: use it only for someone you mean to notify |

Pin code permalinks to a **short commit SHA, never a branch**: a branch moves
and its line numbers rot.

Link **dependency code** too: a framework method, a gem's class. Pin to the
version actually resolved (the lockfile's git revision or release tag), and
take line numbers from the installed source (the plugin's `find-gem` for Ruby
gems), not from memory.

### With pr_links

`pr_links` does the linking; the `pr-links` skill covers it in full. A hook may
already run it when you open a PR or set its body: its report names what it
linked and which references are left for you. If no report comes, run
`pr_links <pr-url> --apply` yourself once the PR is open, then settle what it
leaves. To link a draft first: `pr_links --body /tmp/pr-<branch>.md --apply`.

Edit an open PR from its live body (`gh pr view --json body`), not from the
local draft, which lacks the links. If more than about 10 seconds have passed
since you read it, read it again before writing: the hook or a person may have
changed it.

## Contributing upstream

External repos, plugins, shared tooling, another team's code:

- **Read the rules first.** Before preparing the PR, read CONTRIBUTING, the AI
  policy (the repo's and the org's `.github` repo), and any CLA. Some projects
  forbid agent-submitted PRs or AI-written descriptions; some refuse
  refactor-only PRs.
- **Minimize the diff** to what the change strictly needs. Don't refactor or
  tidy the surroundings in the same PR; save those observations for a
  follow-up PR or a comment.

## Update with upstream

For a **non-draft PR in review or queued to merge**, use GitHub's server-side
update. It creates a merge commit and keeps existing approvals, which a local
rebase and force-push would dismiss:

```bash
gh pr update-branch <num>
```

It only handles a clean merge, and it moves the remote ahead of your local
copy. So:

- **Clean:** after the server-side update, sync locally: `git pull --rebase`.
- **Conflicts:** there is no server-side update. Rebase locally, resolve, and
  push; the push is the update:

  ```bash
  git fetch origin main
  git rebase origin/main
  # resolve, git rebase --continue
  git push --force-with-lease
  ```

For a **draft PR** there are no approvals to protect: rebase locally and
`git push --force-with-lease`.

## Respond to review comments

When you act on an inline review comment, reply to that comment saying what
changed.

## Merge a stacked PR's base

`gh pr merge --delete-branch` on a PR that another PR is stacked on deletes
the child's base branch, and GitHub then *closes* the child. A closed PR can't
be retargeted, nor reopened once its head has been force-pushed. Retarget the
child first: `gh pr edit <child> --base main`.

To recover: push the old base branch back, reset the child's head to its
pre-close sha, reopen, retarget, then push the new head.

## After the merge

Clean up as soon as you learn a PR merged, whether you merged it or someone else
did. A finished worktree keeps its build output, often gigabytes of it.

1. **Check nothing is left behind.** The PR should hold the branch's last commit,
   and `git -C <path> status --porcelain` should print nothing:

   ```bash
   gh pr view <num> --json state,commits --jq '.state, .commits[-1].oid'
   git rev-parse <branch>
   ```

2. **Remove its worktree**, which takes the build output with it:
   `git worktree remove <path>`. Never `--force`: a refusal means there are
   changes to look at. Leave one that another session or agent is using.
3. **Delete the local branch:** `git branch -D <branch>`. After a squash or
   rebase merge `-d` refuses, which is why step 1 comes first.
4. **Remove the scratch you made for it:** clones, build dirs, copied data.
