# trekr

Answers two questions about Ruby code that grep can't: which method does this
call actually run, and which call sites can really reach this method? Claude
gets both from [`trekr`](https://github.com/dpep/trekr), which works out each
call's receiver instead of matching names.

This plugin is a skill and an LSP server that connect Claude Code to the
`trekr` CLI.

## Install

```sh
brew install dpep/tools/trekr   # or: cargo install trekr
```

```
/plugin marketplace add dpep/claude
/plugin install trekr@dpep
```

Then start a new session. There is nothing to index by hand: the first question
in a checkout does it.

`trekr` must be on `PATH`; if it's missing, you get a message at session start.
To have it installed and upgraded for you, turn on **Install and upgrade tools
automatically** in `/config`. That setting belongs to the
[`tools`](../tools/README.md) plugin, which comes with this one.

If you use the `ruby-lsp` plugin, disable it. Claude Code sends each file
extension to one server, so only one of the two answers for `.rb`.

## What you get

- **The skill** teaches Claude the CLI: what a call runs (`--def`), who calls a
  method (`--refs`), what looks unused (`--dead`), a class's ancestors
  (`--ancestors`), and a file's outline (`--symbols`).
- **The LSP server** answers Claude Code's `LSP` tool for Ruby, ERB, Haml and
  RABL files: definitions, references, hover, symbols, implementations and call
  hierarchy. It also reports Ruby syntax errors after an edit.

Ask in plain words: "what does this `save` call run?", "who calls
`Order#cancel`?", "what in `app/models` looks unused?"

## If it doesn't work

Run `/plugin` and open the **Errors** tab. For anything it doesn't explain, see
[trekr's setup guide](https://github.com/dpep/trekr/blob/main/claude/INSTALL.md#troubleshooting).
If Claude keeps using `grep`, add
[this line](https://github.com/dpep/trekr/blob/main/claude/INSTALL.md#3-tell-claude-when-to-use-it)
to your `CLAUDE.md`.
