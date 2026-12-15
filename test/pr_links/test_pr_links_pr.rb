# frozen_string_literal: true

# A PR as the source (URL, OWNER/REPO#N, REPO#N, N, piped), --apply, and the
# hook that runs it. `gh` is a stub serving one PR of the widget repo.

require_relative "repos"
load PrLinksHelper::BIN unless defined?(PrLinks::CLI)

class PrLinksPrTest < Minitest::Test
  include PrLinksHelper

  URL = "https://github.com/acme/widget/pull/7"
  LINKED = %r{\[`Widget::Added#fresh`\]\(https://github.com/someone/widget/blob/\h+/lib/widget/added.rb#L3\)}.freeze

  # Serves and records the PR's body in files.
  GH = <<~'SH'
    #!/bin/sh
    echo "$*" >> "$GH_DIR/log"
    case "$1 $2" in
      "pr view")
        if [ "$3 $5" != "7 acme/widget" ]; then echo "no such PR" >&2; exit 1; fi
        ruby -rjson -e 'm = JSON.parse(File.read(ARGV[0])); m["body"] = File.read(ARGV[1]); puts JSON.generate(m)' "$GH_DIR/meta.json" "$GH_DIR/body" ;;
      "pr edit") cat > "$GH_DIR/body" ;;
      "api user") echo acme ;;
      "repo clone") git clone -q --no-checkout "$GH_DIR/origin" "$4" ;;
      *) echo "unexpected: $*" >&2; exit 1 ;;
    esac
  SH

  def setup
    @dir = Dir.mktmpdir
    @repo = Repos.widget
    File.write(File.join(@dir, "gh"), GH)
    File.chmod(0o755, File.join(@dir, "gh"))
    File.write(File.join(@dir, "meta.json"), JSON.generate(
                                               "baseRefOid" => Repos.git(@repo, "rev-parse", "origin/main"),
                                               "headRefOid" => Repos.git(@repo, "rev-parse", "feature"),
                                               "headRepository" => { "name" => "widget" }, "headRepositoryOwner" => { "login" => "someone" }
                                             ))
    self.body = "`Widget::Added#fresh`\n"
    @env = ENV_VARS.merge("PATH" => "#{@dir}:#{ENV["PATH"]}", "GH_DIR" => @dir,
                          "XDG_CONFIG_HOME" => @dir, "XDG_STATE_HOME" => @dir)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def body=(text)
    File.write(File.join(@dir, "body"), text)
  end

  def body
    File.read(File.join(@dir, "body"))
  end

  def gh_log
    File.read(File.join(@dir, "log"))
  end

  def run_bin(*args, dir: @repo, env: {}, stdin: "")
    out, err, st = Open3.capture3(@env.merge(env), BIN, *args, chdir: dir, stdin_data: stdin)
    [out, err, st.exitstatus]
  end

  def auto(*args)
    out, err, st = run_bin("auto", *args)
    assert_equal 0, st, err
    out
  end

  def log
    run_bin("log", "--ndjson")[0].lines.map { |l| JSON.parse(l) }
  end

  def hook(command, stdout: "#{URL}\n")
    payload = { "cwd" => @repo, "tool_input" => { "command" => command }, "tool_response" => { "stdout" => stdout } }
    out, err, st = Open3.capture3(@env, BIN, "hook", stdin_data: JSON.generate(payload))
    assert_equal [0, ""], [st.exitstatus, err]
    out.empty? ? nil : JSON.parse(out).dig("hookSpecificOutput", "additionalContext")
  end

  def test_pr_refs
    {
      URL => ["acme/widget", 7], "#{URL}/files#diff-1" => ["acme/widget", 7], "acme/widget#7" => ["acme/widget", 7],
      "widget#7" => ["widget", 7], "#7" => [nil, 7], "7" => [nil, 7], "\n#{URL}\n" => ["acme/widget", 7],
      "widget" => nil, "see #7" => nil, "#7\n\nmore" => nil, "https://github.com/acme/widget/issues/7" => nil
    }.each { |s, want| want ? assert_equal(want, PrLinks::CLI.pr_ref(s), s) : assert_nil(PrLinks::CLI.pr_ref(s), s) }
  end

  def test_every_spelling_of_a_pr_prints_the_linked_body
    ["7", "#7", "widget#7", "acme/widget#7", URL].each do |source|
      out, err, st = run_bin(source)
      assert_match(LINKED, out, "#{source}\n#{err}")
      assert_equal 0, st, err
    end
    refute_match(/pr edit/, gh_log)
  end

  def test_a_piped_pr_is_a_pr_and_a_piped_body_is_a_body
    out, err, = run_bin(stdin: "\n#{URL}\n")
    assert_match(LINKED, out, err)
    out, err, = run_bin(stdin: "`Widget::Added#fresh`, like #7\n")
    assert_match(/#{LINKED}, like #7/, out, err)
  end

  def test_apply_edits_the_pr_once
    out, err, st = run_bin("widget#7", "--apply")
    assert_equal ["", 0], [out, st], err
    assert_match(LINKED, body)
    assert_includes err, "applied to #{URL}"
    run_bin("widget#7", "--apply")
    assert_equal 1, gh_log.scan("pr edit").size, "nothing left to link, so no second edit"
  end

  # Elsewhere, the repo is cloned into the cache, and a head no branch holds is fetched.
  def test_links_from_outside_the_repo
    origin = File.join(@dir, "origin")
    Repos.git(@dir, "clone", "-q", "--bare", @repo, origin)
    Repos.git(origin, "update-ref", "refs/pull/7/head", "feature")
    Repos.git(origin, "symbolic-ref", "HEAD", "refs/heads/main")
    Repos.git(origin, "branch", "-D", "feature", "local")
    out, err, st = run_bin("widget#7", dir: @dir, env: { "PR_LINKS_CACHE" => File.join(@dir, "cache") })
    assert_match(LINKED, out, err)
    assert_equal 0, st, err
  end

  def test_unknown_pr_exits_2
    _, err, st = run_bin("widget#8")
    assert_equal 2, st
    assert_match(/gh pr view: no such PR/, err)
  end

  # --- the hook ---

  def test_hook_links_a_created_pr_and_reports_what_is_left
    auto("on")
    self.body = "`Widget::Added#fresh` and `price`\n"
    context = hook("cd x && gh pr create --draft --body-file b.md | tail -1")
    assert_match(LINKED, body)
    assert_match(/added links to the description of #{URL}/, context)
    assert_match(/`price` is a plain word/, context)
    refute_match(/Widget::Added#fresh/, context, "links made need no decision")
  end

  def test_hook_only_reports_until_turned_on
    context = hook("gh pr create --fill")
    refute_match(LINKED, body)
    assert_match(/can link 1 reference.* `pr_links #{URL} --apply`.*`pr_links auto on`/, context)
  end

  def test_the_most_specific_auto_setting_wins
    auto("on")
    auto("off", "Acme")
    assert_nil hook("gh pr create --fill")
    refute_match(LINKED, body)
    assert_equal "auto: on\n  acme: off\n  acme/widget: on\n", auto("on", "acme/widget")
    hook("gh pr create --fill")
    assert_match(LINKED, body)
    assert_equal 2, run_bin("auto", "maybe")[2]
  end

  def test_hook_is_silent_with_nothing_to_link
    auto("on")
    self.body = "Plain prose.\n"
    assert_nil hook("gh pr create --fill")
  end

  def test_hook_links_an_edit_only_when_it_sets_the_body
    auto("on")
    ["gh pr edit 7 --add-label bug", "gh pr view 7", "rg 'gh pr create' docs", "gh pr create --help"].each do |cmd|
      assert_nil hook(cmd, stdout: cmd.end_with?("--help") ? "usage\n" : "#{URL}\n"), cmd
    end
    refute_match(LINKED, body)
    hook("gh pr edit 7 --body-file b.md")
    assert_match(LINKED, body)
  end

  # --- the log ---

  def test_log_says_what_each_run_did_and_why_the_hook_did_not
    auto("on")
    self.body = "`Widget::Added#fresh` and `price`\n"
    hook("gh pr create --fill")
    hook("gh pr create --fill >/dev/null", stdout: "")
    auto("off", "acme")
    hook("gh pr create --fill")
    run_bin("widget#8")
    run, quiet, off, failed = log
    assert_equal ["hook", URL, true, 1], run.values_at("via", "pr", "applied", "exit")
    assert_equal 1, run["counts"]["linked"]
    assert_equal "price", run["review"][0][0]
    assert_equal ["no PR URL in the command's output", "auto is off"], [quiet, off].map { |r| r["skipped"] }
    assert_equal ["cli", 2], failed.values_at("via", "exit")
    assert_match(/no such PR/, failed["error"])
    assert_match(/hook   #{URL}: applied, 1 linked, 1 to review, [\d.]+s$/, run_bin("log")[0].lines.first)
  end

  def test_log_is_capped
    path = File.join(@dir, "pr_links/log.jsonl")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "x" * (PrLinks::Log::MAX + 1))
    run_bin("widget#7")
    assert_operator File.size(path), :<, 10_000
    assert File.exist?("#{path}.1")
  end

  def test_unused_snapshots_are_pruned
    cache = File.join(@dir, "cache")
    old = File.join(cache, "acme__widget", "0" * 40)
    index = File.join(cache, "cops", "rubocop-1.0.json")
    [old, File.dirname(index)].each { |d| FileUtils.mkdir_p(d) }
    File.write(index, "{}")
    [old, index].each { |f| File.utime(Time.at(0), Time.at(0), f) }
    run_bin("widget#7", env: { "PR_LINKS_CACHE" => cache })
    refute File.exist?(old)
    assert File.exist?(index)
    refute_empty Dir.glob(File.join(cache, "acme__widget/*")), "those in use stay"
  end
end
