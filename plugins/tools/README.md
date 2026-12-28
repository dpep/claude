# tools

Looks after the command-line tools other `dpep` plugins need. You don't install
it yourself: it comes with the plugins that use it, such as `trekr`.

At session start it checks each tool those plugins declare. If one is missing,
or installed but not on your `PATH`, it tells you once and gives you the fix.

## Automatic installs

Off by default. Turn on **Install and upgrade tools automatically** in
`/config`, and in the background it will:

- `brew install` a tool that is missing
- `brew upgrade` a tool Homebrew installed, checking once a day

It only installs from the [`dpep/tools`](https://github.com/dpep/homebrew-tools)
tap. A tool you installed another way, with Cargo or linked from a checkout, is
left alone.

When an install fails:

| Failure | What happens |
| --- | --- |
| Network trouble, or Homebrew is busy | Retried after an hour, then daily. You hear about it after three days. |
| Anything else | Retried once after an hour. Then you're told why, and it waits for a new version. |

Retries happen at session start.

## Commands

Ask Claude, or run these through it:

```sh
dpep-tools status          # each tool, and anything wrong with it
dpep-tools install trekr   # install or upgrade now, even if paused or turned off
```

Every install, upgrade and failure is logged in
`~/.claude/plugins/data/tools-dpep/log.jsonl`.

Needs Ruby 2.6 or later, which macOS includes. Without Ruby it does nothing.

## Adding a tool

In the plugin that needs it, add `"dependencies": ["tools"]` to `plugin.json`
and a `dpep-tools.json` at the plugin root:

```json
{
  "tools": [
    {
      "bin": "trekr",
      "formula": "trekr",
      "crate": "trekr",
      "without": "the trekr skill and LSP server have nothing to run"
    }
  ]
}
```

`formula` is a name in the `dpep/tools` tap. `crate` is what to suggest when
there is no Homebrew.
