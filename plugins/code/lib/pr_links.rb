# frozen_string_literal: true

# pr_links: find the code references in a PR description and link each to a
# permalink pinned at the PR's base or head commit. `pr_links --help` for usage.
#
# One pass finds every ref (Markdown.scan marks what is prose and what is not),
# Linker resolves each to candidates and picks one only when it is sure, and the
# outputs consume that list: --json/--ndjson report it, the default prints the
# body with the chosen links applied. Stdlib only, Ruby 2.6.

require "json"
require "open3"
require "optparse"
require "fileutils"
require "tmpdir"
require "open-uri"
require "rubygems/package"
require "stringio"
require "time"
require "timeout"
require "yaml"
require "zlib"

module PrLinks
  class UsageError < StandardError; end
  class TimedOut < UsageError; end
end

# Every part, here and not in each other: some need one another. Steps starts its clock, which
# is Log's, as it loads.
require_relative "pr_links/ref"
require_relative "pr_links/log"
require_relative "pr_links/steps"
require_relative "pr_links/settings"
require_relative "pr_links/state"
require_relative "pr_links/markdown"
require_relative "pr_links/git"
require_relative "pr_links/tool"
require_relative "pr_links/github"
require_relative "pr_links/checkouts"
require_relative "pr_links/target"
require_relative "pr_links/jira"
require_relative "pr_links/cops"
require_relative "pr_links/snapshots"
require_relative "pr_links/linker"
require_relative "pr_links/report"
require_relative "pr_links/cops_command"
require_relative "pr_links/hook"
require_relative "pr_links/cli"
