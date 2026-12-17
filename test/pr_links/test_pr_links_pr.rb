# frozen_string_literal: true

# A PR as the source (URL, OWNER/REPO#N, REPO#N, N, piped), --apply, and the
# hook that runs it. `gh` is a stub serving one PR of the widget repo.

require_relative "repos"

class PrLinksPrTest < Minitest::Test
  include PrLinksHelper

  URL = "https://github.com/acme/widget/pull/7"
  LINKED = %r{\[`Widget::Added#fresh`\]\(https://github.com/someone/widget/blob/\h+/lib/widget/added.rb#L3\)}.freeze

  # Serves and records the PR's body in files.
  GH = <<~'SH'
    #!/bin/sh
    echo "$*" >> "$GH_DIR/log"
    if [ "$1 $2" = "$GH_SLOW" ]; then sleep "$GH_SECONDS" & echo $! > "$GH_DIR/pid"; wait; fi
    case "$1 $2" in
      "pr view")
        if [ "$3 $5" != "7 acme/widget" ]; then echo "no such PR" >&2; exit 1; fi
        ruby -rjson -e 'm = JSON.parse(File.read(ARGV[0])); m["body"] = File.read(ARGV[1]); puts JSON.generate(m)' "$GH_DIR/meta.json" "$GH_DIR/body" ;;
      "pr edit") cat > "$GH_DIR/body" ;;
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
    @no_rq = rq_listing({}) # the suite's own index lists the test repos
  end

  # The environment for an rq that has indexed these checkouts: {OWNER/NAME => directory}.
  def rq_listing(checkouts)
    rows = checkouts.map { |repo, dir| { "repo" => "github.com/#{repo}", "root" => dir } }
    rq = File.join(@dir, "rq")
    File.write(rq, <<~SH)
      #!/bin/sh
      if [ "$1 $2" = "--status --json" ]; then echo '#{JSON.generate(rows)}'; else PATH="#{ENV["PATH"]}" exec rq "$@"; fi
    SH
    File.chmod(0o755, rq)
    { "PR_LINKS_RQ" => rq }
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

  def hook(command, stdout: "#{URL}\n", cwd: @repo, env: {})
    payload = { "cwd" => cwd, "tool_input" => { "command" => command }, "tool_response" => { "stdout" => stdout } }
    out, err, st = Open3.capture3(@env.merge(env), BIN, "hook", stdin_data: JSON.generate(payload))
    assert_equal [0, ""], [st.exitstatus, err]
    out.empty? ? nil : JSON.parse(out).dig("hookSpecificOutput", "additionalContext")
  end

  def test_pr_refs
    {
      URL => ["acme/widget", 7], "#{URL}/files#diff-1" => ["acme/widget", 7], "acme/widget#7" => ["acme/widget", 7],
      "widget#7" => ["widget", 7], "#7" => [nil, 7], "7" => [nil, 7], "\n#{URL}\n" => ["acme/widget", 7],
      "github.com/acme/widget/pull/7" => ["acme/widget", 7], "www.github.com/acme/widget/pull/7/files" => ["acme/widget", 7],
      "http://github.com/acme/widget/pull/7" => ["acme/widget", 7], "github.com/acme/widget" => nil, "notgithub.com/acme/widget/pull/7" => nil,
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

  def test_outside_the_repo_it_says_where_to_run
    _, err, st = run_bin("widget#7", "--apply", dir: @dir, env: @no_rq)
    assert_equal 2, st
    assert_match(/run this from a checkout of widget, or point to one with `-C DIR`, once \(.* is not a checkout of a GitHub repo\)/, err)
    _, err, = run_bin("acme/other#7", env: @no_rq)
    assert_match(/checkout of acme\/other, .* is a checkout of acme\/widget/, err)
    refute File.exist?(File.join(@dir, "log")), "gh is never asked"
    out, err, = run_bin("acme/widget#7", "-C", @repo, dir: @dir)
    assert_match(LINKED, out, err)
  end

  def test_hook_outside_the_repo_tells_claude_what_to_run
    auto("on")
    context = hook("gh pr create --fill", cwd: @dir, env: @no_rq)
    assert_match(/did not look at #{URL}.*`pr_links #{URL} --apply -C DIR`.*do not clone/, context)
    auto("report")
    refute_match(/--apply/, hook("gh pr create --fill", cwd: @dir, env: @no_rq))
    refute_match(LINKED, body)
  end

  # --- checkouts it has seen ---

  def known
    JSON.parse(File.read(File.join(@dir, "pr_links/checkouts.json")))
  end

  def know(dirs)
    FileUtils.mkdir_p(File.join(@dir, "pr_links"))
    File.write(File.join(@dir, "pr_links/checkouts.json"), JSON.generate(dirs))
  end

  def copy(name, owner: "acme")
    dir = File.join(@dir, name)
    Repos.git(@dir, "clone", "-q", @repo, dir)
    Repos.git(dir, "remote", "set-url", "origin", "git@github.com:#{owner}/widget.git")
    File.realpath(dir)
  end

  def test_a_repo_seen_once_is_found_from_anywhere
    run_bin("7")
    [URL, "widget#7"].each do |source|
      out, err, st = run_bin(source, dir: @dir, env: @no_rq)
      assert_equal 0, st, err
      assert_match(LINKED, out)
      assert_includes err, "reading the code in #{File.realpath(@repo)}"
    end
    assert_equal File.realpath(@repo), log.last["checkout"]
    _, _, st = run_bin("7", dir: @dir, env: @no_rq)
    assert_equal 2, st, "a bare number names no repo"
  end

  def test_the_hook_links_from_another_repo
    run_bin("7")
    auto("on")
    context = hook("gh pr create --fill", cwd: @dir, env: @no_rq)
    assert_match(/added links/, context)
    refute_match(/reading the code/, context)
    assert_match(LINKED, body)
  end

  def test_a_checkout_that_moved_on_is_forgotten
    other = copy("other", owner: "zeta")
    [File.join(@dir, "gone"), other].each do |dir|
      know("acme/widget" => dir, "acme/gadget" => "/elsewhere")
      _, err, st = run_bin(URL, dir: @dir, env: @no_rq)
      assert_equal 2, st
      assert_includes err, "run this from a checkout of acme/widget"
      assert_equal ["acme/gadget"], known.keys
    end
  end

  def test_it_remembers_the_main_worktree_and_keeps_it
    main = copy("main")
    Repos.git(main, "worktree", "add", "-q", "--detach", File.join(@dir, "tree"))
    run_bin(URL, "-C", File.join(@dir, "tree"))
    assert_equal({ "acme/widget" => main }, known)
    run_bin(URL, "-C", copy("throwaway"))
    assert_equal({ "acme/widget" => main }, known)
  end

  def test_rq_knows_checkouts_too
    fork = copy("fork", owner: "someone")
    Repos.git(fork, "remote", "add", "upstream", "git@github.com:acme/widget.git")
    out, err, = run_bin(URL, dir: @dir, env: rq_listing("someone/widget" => fork))
    assert_match(LINKED, out)
    assert_includes err, "reading the code in #{fork}"
    assert_equal({ "acme/widget" => fork }, known)
  end

  def test_a_name_two_known_repos_share_needs_an_owner
    know("acme/widget" => copy("one"), "zeta/widget" => copy("two", owner: "zeta"))
    _, err, st = run_bin("widget#7", "--apply", dir: @dir, env: @no_rq)
    assert_equal 2, st
    assert_includes err, "widget could be acme/widget or zeta/widget: name the owner"
    out, err, = run_bin("acme/widget#7", dir: @dir, env: @no_rq)
    assert_match(LINKED, out, err)
  end

  def test_a_broken_list_of_checkouts_fails_nothing
    FileUtils.mkdir_p(File.join(@dir, "pr_links"))
    File.write(File.join(@dir, "pr_links/checkouts.json"), "[")
    _, err, st = run_bin("7")
    assert_equal 0, st, err
    assert_equal ["acme/widget"], known.keys
  end

  def test_fetches_a_head_the_checkout_lacks
    origin = File.join(@dir, "origin")
    Repos.git(@dir, "clone", "-q", "--bare", @repo, origin)
    Repos.git(origin, "update-ref", "refs/pull/7/head", "feature")
    Repos.git(origin, "symbolic-ref", "HEAD", "refs/heads/main")
    Repos.git(origin, "branch", "-D", "feature", "local")
    checkout = File.join(@dir, "checkout")
    Repos.git(@dir, "clone", "-q", origin, checkout)
    out, err, st = run_bin("acme/widget#7", "-C", checkout)
    assert_match(LINKED, out, err)
    assert_equal 0, st, err
  end

  # --- snapshots, and the worktrees that save making one ---

  # The commits a run had to make a snapshot of.
  def snapshots_after(*args)
    cache = Dir.mktmpdir(nil, @dir)
    out, err, = run_bin("7", *args, env: { "PR_LINKS_CACHE" => cache })
    assert_match(LINKED, out, err)
    Dir.children(File.join(cache, "acme__widget"))
  rescue Errno::ENOENT
    []
  end

  def test_a_clean_worktree_at_the_commit_needs_no_snapshot
    copy = File.join(@dir, "copy")
    Repos.git(@dir, "clone", "-q", "--no-local", @repo, copy)
    head = [Repos.git(copy, "rev-parse", "feature")]
    assert_empty snapshots_after("--repo", "acme/widget", "-C", copy)
    scratch = File.join(copy, "scratch.rb")
    File.write(scratch, "module Widget\n  class Added\n    def fresh; end\n  end\nend\n")
    assert_equal head, snapshots_after("--repo", "acme/widget", "-C", copy), "an untracked file could answer"
    File.delete(scratch)
    Repos.git(copy, "checkout", "-q", "--detach", "HEAD~1")
    assert_equal head, snapshots_after("--repo", "acme/widget", "-C", copy), "at another commit"
    Repos.git(copy, "worktree", "add", "-q", File.join(@dir, "tree"), "feature")
    assert_empty snapshots_after("--repo", "acme/widget", "-C", copy), "another worktree serves"
  end

  # The hook runs while Claude goes on editing the checkout.
  def test_a_worktree_edited_mid_run_is_not_trusted
    copy = File.join(@dir, "copy")
    Repos.git(@dir, "clone", "-q", "--no-local", @repo, copy)
    trekr = File.join(@dir, "trekr")
    File.write(trekr, <<~SH)
      #!/bin/sh
      [ "$PWD" = "#{File.realpath(@dir)}/copy" ] && echo "# edit" >> lib/widget/added.rb
      PATH="#{ENV["PATH"]}" exec trekr "$@"
    SH
    File.chmod(0o755, trekr)
    cache = File.join(@dir, "cache")
    out, err, = run_bin("7", "--repo", "acme/widget", "-C", copy, env: { "PR_LINKS_TREKR" => trekr, "PR_LINKS_CACHE" => cache })
    assert_match(LINKED, out, err)
    assert_equal 1, Dir.glob(File.join(cache, "acme__widget/*")).size, "answered again from a snapshot"
  end

  def test_a_run_beaten_to_a_snapshot_uses_it
    git = File.join(@dir, "git")
    File.write(git, <<~SH)
      #!/bin/sh
      PATH="#{ENV["PATH"]}"
      git "$@" || exit
      [ "$3 $4" = "checkout -q" ] && cp -R "$2" "${2%.tmp*}"
      exit 0
    SH
    File.chmod(0o755, git)
    copy = File.join(@dir, "copy")
    Repos.git(@dir, "clone", "-q", "--no-local", @repo, copy)
    File.write(File.join(copy, "scratch.rb"), "")
    assert_equal [Repos.git(copy, "rev-parse", "feature")], snapshots_after("--repo", "acme/widget", "-C", copy)
  end

  # Entries whose `if` both match a command would edit the PR at the same time.
  def test_one_hook_handles_a_command
    hooks = JSON.parse(File.read(File.expand_path("../hooks/hooks.json", File.dirname(BIN))))
    assert_equal 1, JSON.generate(hooks["hooks"]["PostToolUse"]).scan("pr_links hook").size
  end

  def test_parallel_runs_keep_every_checkout
    code = "load ARGV.shift; PrLinks::Checkouts.new(nil).remember(ARGV[0], PrLinks::Git.new(Dir.pwd))"
    names = ("a".."j").map { |c| "acme/#{c}" }
    names.map { |n| Thread.new { Open3.capture3(@env, "ruby", "-e", code, BIN, n, chdir: @repo) } }.each(&:join)
    assert_equal names, JSON.parse(File.read(File.join(@dir, "pr_links/checkouts.json"))).keys.sort
  end

  def test_a_settings_file_of_the_wrong_shape_is_named
    FileUtils.mkdir_p(File.join(@dir, "pr_links"))
    file = File.join(@dir, "pr_links/config.json")
    ["[]", '{"scopes":[]}'].each do |text|
      File.write(file, text)
      _, err, st = run_bin("auto")
      assert_equal 2, st
      assert_match(/\Apr_links: #{file}: /, err)
    end
  end

  def test_a_bare_number_in_a_fork_is_the_upstream_pr
    fork = File.join(@dir, "fork")
    Repos.git(@dir, "clone", "-q", "--no-local", @repo, fork)
    Repos.git(fork, "remote", "set-url", "origin", "git@github.com:someone/widget.git")
    Repos.git(fork, "remote", "add", "upstream", "git@github.com:acme/widget.git")
    assert_match(LINKED, run_bin("7", dir: fork)[0])
  end

  def test_an_inherited_git_dir_is_ignored
    out, err, = run_bin("7", env: { "GIT_DIR" => "/nonexistent" })
    assert_match(LINKED, out, err)
  end

  def test_unknown_pr_exits_2
    _, err, st = run_bin("widget#8")
    assert_equal 2, st
    assert_match(/gh pr view: no such PR/, err)
  end

  def test_apply_writes_the_whole_body_to_that_pr
    ref = "`lib/widget/added.rb:3`"
    before = "## Why 🌲\r\n\r\n<!-- template\r\n\r\n#{ref}\r\n\r\n-->\r\n- [ ] see #{ref}, then `go`\r\n\r\n```rb\r\n#{ref}\r\n```\r\nlast line, no newline"
    self.body = before
    run_bin("widget#7", "--apply")
    after = File.binread(File.join(@dir, "body")).force_encoding("UTF-8")
    url = after[%r{\(https://github.com/someone/widget/blob/\h{7}/lib/widget/added.rb#L3\)}]
    assert_equal before.sub("see #{ref}", "see [#{ref}]#{url}"), after
    assert_equal "pr edit 7 -R acme/widget --body-file -", gh_log.lines.last.chomp
  end

  def test_a_refused_edit_exits_2
    File.write(File.join(@dir, "gh"), GH.sub('"pr edit") cat > "$GH_DIR/body" ;;', '"pr edit") echo "HTTP 403" >&2; exit 1 ;;'))
    _, err, st = run_bin("widget#7", "--apply")
    assert_equal 2, st, err
    refute_includes err, "applied to"
  end

  # Runs the script as if it had taken `seconds`, over a PR edited as it was read.
  def apply_after(seconds)
    File.write(File.join(@dir, "gh"), GH.sub('"$GH_DIR/body" ;;', '"$GH_DIR/body"; [ -f "$GH_DIR/edited" ] || echo "One more line." | tee "$GH_DIR/edited" >> "$GH_DIR/body" ;;'))
    code = "load ARGV.shift; PrLinks::Steps.define_singleton_method(:elapsed) { #{seconds} }; exit PrLinks::CLI.main(ARGV)"
    _, err, st = Open3.capture3(@env, "ruby", "-e", code, BIN, "7", "--apply", chdir: @repo)
    [err, st.exitstatus]
  end

  def test_a_slow_run_leaves_a_description_edited_meanwhile
    err, st = apply_after(21)
    assert_equal 2, st
    assert_match(/changed while this ran, so nothing was applied/, err)
    assert_equal "`Widget::Added#fresh`\nOne more line.\n", body
  end

  def test_a_quick_run_does_not_read_the_description_again
    assert_equal 0, apply_after(19).last
    assert_equal 1, gh_log.scan("pr view").size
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

  def test_hook_does_not_ask_for_what_it_fixed
    wrong = "[`Widget::Added#fresh`](https://github.com/someone/widget/blob/#{Repos.git(@repo, "rev-parse", "feature")}/lib/widget/added.rb#L1)\n"
    self.body = wrong
    assert_match(/can link 1 reference/, hook("gh pr create --fill"))
    auto("on")
    context = hook("gh pr create --fill")
    assert_match(LINKED, body)
    refute_match(/settle/, context)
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

  def test_which_commands_and_output_the_hook_acts_on
    ["gh pr edit 7 -b x", "gh pr edit 7 -F b.md", "GH_HOST=github.com gh pr create --fill"].each { |c| assert hook(c), c }
    assert_nil hook("gh pr create", stdout: "a pull request already exists: #{URL}\n")
    assert_match(/no such PR/, hook("gh pr create", stdout: "#{URL}\nhttps://github.com/acme/widget/pull/8\n"))
  end

  def test_a_payload_the_hook_cannot_read_is_no_error
    out, _, st = Open3.capture3(@env, BIN, "hook", stdin_data: "{")
    assert_equal ["", 0], [out, st.exitstatus]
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
    assert_equal %w[--timeout 300], run["args"].last(2), "the hook never runs unbounded"
    assert_equal 1, run["counts"]["linked"]
    assert_equal "price", run["review"][0][0]
    assert_equal ["no PR URL in the command's output", "auto is off"], [quiet, off].map { |r| r["skipped"] }
    assert_equal ["cli", 2], failed.values_at("via", "exit")
    assert_match(/no such PR/, failed["error"])
    assert_match(/hook   #{URL}: applied, 1 linked, 1 to review, [\d.]+s( \(.+\))?$/, run_bin("log")[0].lines.first)
  end

  def test_log_breaks_a_run_down_by_step
    run_bin("widget#7", env: { "GH_SLOW" => "pr view", "GH_SECONDS" => "0.5" })
    run = log.last
    assert_operator run["steps"]["gh pr view"], :>=, 0.5
    assert_in_delta run["seconds"], run["steps"].values.sum, 0.5, "the steps add up to the run"
    assert_match(/[\d.]+s \(.*gh pr view [\d.]+.*\)$/, run_bin("log")[0].lines.last)
  end

  # --- --timeout ---

  def test_timeout_ends_the_run_and_what_it_started
    started = PrLinks::Log.clock
    _, err, st = run_bin("widget#7", "--apply", "--timeout", "1", env: { "GH_SLOW" => "pr view", "GH_SECONDS" => "30" })
    assert_operator PrLinks::Log.clock - started, :<, 15
    assert_equal [2, "pr_links: timed out after 1s, during gh pr view\n"], [st, err]
    refute_match(LINKED, body)
    assert_match(/timed out/, log.last["error"])
    assert_operator log.last["steps"]["gh pr view"], :>=, 0.9
    pid = File.read(File.join(@dir, "pid")).to_i
    assert_raises(Errno::ESRCH, "gh's own child is gone too") { 20.times { Process.kill(0, pid) && sleep(0.1) } }
  end

  def test_a_run_within_its_timeout_is_unaffected
    _, err, st = run_bin("widget#7", "--apply", "--timeout", "60")
    assert_equal 0, st, err
    assert_match(LINKED, body)
  end

  def test_a_timeout_during_the_edit_says_it_may_have_landed
    PrLinks::Steps.start
    PrLinks::Steps.limit(0.2)
    e = assert_raises(PrLinks::TimedOut) { PrLinks::Steps.time("gh pr edit") { PrLinks::Steps.capture({}, "sleep", "30") } }
    assert_match(/may have gone through/, e.message)
  ensure
    PrLinks::Steps.start
  end

  def test_timeout_takes_seconds_and_only_where_there_is_work_to_stop
    [%w[widget#7 --timeout 0], %w[widget#7 --timeout soon], %w[log --timeout 5]].each do |args|
      assert_equal 2, run_bin(*args)[2], args.join(" ")
    end
  end

  def test_log_is_capped
    path = File.join(@dir, "pr_links/log.jsonl")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "x" * (PrLinks::Log::MAX + 1))
    run_bin("widget#7")
    assert_operator File.size(path), :<, 10_000
    assert File.exist?("#{path}.1")
  end

  # An answer from the base could be code the PR moved.
  def test_a_warming_index_is_reported_not_worked_around
    rq = File.join(@dir, "rq")
    File.write(rq, "#!/bin/sh\necho '[]'\n[ \"$1\" = --version ] || exit 2\n")
    File.chmod(0o755, rq)
    self.body = "`Thing`\n"
    out, = run_bin("widget#7", "--json", env: { "PR_LINKS_RQ" => rq })
    assert_equal %w[unresolved warming], JSON.parse(out)["refs"][0].values_at("status", "cause")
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
  end

  def test_each_repo_keeps_its_latest_snapshots
    keep = PrLinks::Linker::SNAPSHOTS
    widget = Array.new(keep + 2) { |i| File.join(@dir, "acme__widget", i.to_s) }
    other = File.join(@dir, "acme__gadget", "0")
    [*widget, other].each { |d| FileUtils.mkdir_p(d) }
    PrLinks::Linker.prune(@dir)
    assert_equal widget, widget.select { |d| File.exist?(d) }, "another run may be reading any of them"
    widget.each_with_index { |d, i| File.utime(Time.now - 7200 - i, Time.now - 7200 - i, d) }
    File.utime(Time.now - 9000, Time.now - 9000, other)
    PrLinks::Linker.prune(@dir)
    assert_equal widget.first(keep), widget.select { |d| File.exist?(d) }
    assert File.exist?(other), "counted per repo"
  end
end
