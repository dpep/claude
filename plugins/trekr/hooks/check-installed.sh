#!/usr/bin/env bash
# plugins/trekr/hooks/check-installed.sh — SessionStart hook.
#
# Without the binary the skill has nothing to run and the LSP server fails
# silently. Say so once per session instead.

command -v trekr >/dev/null 2>&1 && exit 0

cat <<'JSON'
{
  "systemMessage": "⚠️  trekr is not on PATH, so its skill and LSP server have nothing to run. Install it: brew install dpep/tools/trekr (or cargo install trekr)",
  "hookSpecificOutput": {
    "hookEventName": "SessionStart",
    "additionalContext": "The trekr plugin is enabled but the trekr binary is not on PATH, so its skill and LSP server do not work this session. If the user asks you to fix it: `brew install dpep/tools/trekr`, or `cargo install trekr` with a Rust toolchain (then confirm ~/.cargo/bin is on PATH). The CLI works as soon as it is installed; the LSP server starts at the next session."
  }
}
JSON
