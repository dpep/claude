# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "yaml"
require "open3"
require "tmpdir"
require "digest"
require "fileutils"

module PrLinksHelper
  ROOT = File.expand_path("../..", __dir__)
  # PR_LINKS_BIN runs the suite against another build (an old one, to see a new test fail):
  # bin/pr_links in a `git worktree` of it, since the script needs its lib/.
  BIN = ENV["PR_LINKS_BIN"] || File.join(ROOT, "plugins/code/bin/pr_links")
  GOLD = YAML.load_file(File.join(__dir__, "gold.yml"))
  LINK = /\[((?:[^\[\]]|\[[^\]]*\])*)\]\(([^()\s]+)\)/.freeze
  # Snapshots, indexes and clones persist here between runs, apart from the user's. Not in
  # $TMPDIR: macOS deletes old files there and leaves the directories, so a clone breaks.
  STATE = File.expand_path("~/.cache/pr_links-test")

  # An executable at `path`. macOS checks a new file on its first run, so each text is
  # written once, beside the clones, and linked to.
  def self.script(path, text)
    kept = File.join(STATE, "stubs", Digest::SHA256.hexdigest(text))
    unless File.exist?(kept)
      FileUtils.mkdir_p(File.dirname(kept))
      tmp = "#{kept}.#{Process.pid}"
      File.write(tmp, text)
      File.chmod(0o755, tmp)
      File.rename(tmp, kept)
    end
    FileUtils.rm_f(path)
    File.symlink(kept, path)
    path
  end

  def script(path, text)
    PrLinksHelper.script(path, text)
  end

  # live/ runs the real trekr and rq. Here they are stand-ins that know of nothing, so these
  # tests are the same on a machine without them: refs resolve by git alone.
  LIVE = ENV["PR_LINKS_LIVE"] == "1"
  FileUtils.mkdir_p(STATE)
  NO_RQ = script(File.join(STATE, "no-rq"), %(#!/bin/sh\necho '{"status": "no_match"}'\n))
  NO_TREKR = script(File.join(STATE, "no-trekr"), <<~SH)
    #!/bin/sh
    case "$1" in
      --refs) echo '{"references": []}' ;;
      --symbols) echo '[]' ;;
      *) echo '{}' ;;
    esac
  SH
  ENV_VARS = {
    "PR_LINKS_CACHE" => File.join(STATE, "snapshots"),
    "TREKR_DB" => File.join(STATE, "trekr.db"),
    "TREKR_USAGE" => "off",
    "RQ_DB" => File.join(STATE, "rq.db"),
    "XDG_CONFIG_HOME" => File.join(STATE, "config"),
    "XDG_STATE_HOME" => File.join(STATE, "state"),
    "PR_LINKS_ACLI" => "/nonexistent/acli", # never the user's JIRA
    "PR_LINKS_TREKR" => LIVE ? ENV.fetch("PR_LINKS_TREKR", "trekr") : NO_TREKR,
    "PR_LINKS_RQ" => LIVE ? "rq" : NO_RQ
  }.freeze
  # Tests that load the script and call into it log there too, not to the user's log.
  ENV.update(ENV_VARS.slice("XDG_CONFIG_HOME", "XDG_STATE_HOME"))
  load BIN

  # Each case's repo is cloned here on first use; offline after that.
  REPOS = File.join(STATE, "gold")

  def fixture(name)
    JSON.parse(File.read(File.join(__dir__, "fixtures", "#{name}.json")))
  end

  # The case's local clone, holding the fixture's base and head shas.
  def clone_for(name)
    c = GOLD["cases"].fetch(name)
    dir = File.join(REPOS, c["repo"].split("/").last)
    meta = fixture(name)
    git = ->(*a) { system("git", "-C", dir, *a, out: File::NULL, err: File::NULL) }
    system("git", "clone", "-q", "https://github.com/#{c["repo"]}.git", dir, exception: true) unless File.directory?(dir)
    # A merged PR's head is often gone from every branch; GitHub keeps it under refs/pull.
    { meta["headRefOid"] => "refs/pull/#{c["pr"]}/head", meta["baseRefOid"] => meta["baseRefOid"] }.each do |sha, ref|
      next if git.call("cat-file", "-e", "#{sha}^{commit}")

      git.call("fetch", "-q", "origin", ref) or raise "cannot fetch #{ref} into #{dir}"
    end
    dir
  end

  def links(body)
    body.scan(LINK)
  end

  def strip(body)
    body.gsub(LINK) { Regexp.last_match(1) }
  end

  # Runs pr_links over `meta` (a `gh pr view` JSON) as the gold case `name` sets it up.
  # Returns [stdout, stderr, exit status].
  def pr_links(name, meta)
    c = GOLD["cases"].fetch(name)
    Dir.mktmpdir do |d|
      path = File.join(d, "pr.json")
      File.write(path, JSON.generate(meta))
      args = ["--repo", c["repo"], "--pr-json", path, "-C", clone_for(name)]
      out, err, st = Open3.capture3(ENV_VARS, BIN, *args)
      # pr_links says to rerun when rq has not finished its first index of a commit.
      out, err, st = Open3.capture3(ENV_VARS, BIN, *args) if err.include?("still warming")
      [out, err, st.exitstatus]
    end
  end
end
