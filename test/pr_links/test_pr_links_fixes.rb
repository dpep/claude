# frozen_string_literal: true

# One test per finding from the senior and gold testers, against small
# synthetic repos (test/repos.rb). Each was seen failing on the old pr_links
# (PR_LINKS_BIN=<old build> script/pr_links-test.sh -n /Fixes/).

require_relative "repos"

class PrLinksFixesTest < Minitest::Test
  include PrLinksBody

  # --- wrong links ---

  def test_coincident_line_inside_a_hunk_is_ambiguous
    out, err, = run_body("closes at f.rb:3, blank f.rb:4, and f.rb:7\n", dir: Repos.five)
    assert_equal "closes at f.rb:3, blank f.rb:4, and f.rb:7\n", out
    assert_match(/f.rb:3: f.rb#L3 reads the same at base and head, but the PR changed or moved the code around it/, err)
    assert_match(/f.rb:7: .*\n.*#L7  "end"\n.*#L7  "end"/, err)
  end

  def test_ranges_link_whole_or_not_at_all
    body = "lib/widget/added.rb#L3-L5 and lib/widget/added.rb:3-5 and `lib/widget/added.rb#L3-L5`\n"
    out, = run_body(body)
    range = %r{#{HEAD}\h+/lib/widget/added.rb#L3-L5\)}
    assert_equal 3, out.scan(range).size, out
    refute_match(/\)-L?5/, out)
  end

  def test_range_on_changed_lines_is_ambiguous_with_both_ranges
    doc = json("lib/widget.rb#L10-L20\n")
    r = ref(doc, "lib/widget.rb#L10-L20")
    assert_equal "ambiguous", r["status"]
    assert_equal [[10, 20, "base"], [10, 20, "head"]], r["candidates"].map { |c| [c["line"], c["end_line"], c["side"]] }
  end

  # --- crashes ---

  def test_non_utf8_body_exits_2_without_a_trace
    _, err, st = run_body("ok `Widget::Added#fresh` caf\xE9\n".b)
    assert_equal 2, st
    assert_match(/not valid UTF-8 \(first bad byte at offset 28\)/, err)
    refute_match(/\.rb:\d+:in /, err)
  end

  def test_missing_tool_degrades
    out, err, st = run_body("`Widget::Added#fresh` and `lib/widget.rb`\n", env: { "PR_LINKS_TREKR" => "/nonexistent/trekr" })
    assert_equal 1, st
    refute_match(/\.rb:\d+:in |Errno/, err)
    assert_match(/unresolved \(tool missing\):\n  `Widget::Added#fresh`: trekr \(\/nonexistent\/trekr\) not found/, err)
    assert_includes out, "[`lib/widget.rb`](#{HEAD}"
    doc = json("`Widget::Added#fresh`\n", env: { "PR_LINKS_TREKR" => "/nonexistent/trekr" })
    assert_equal ["trekr (/nonexistent/trekr)"], doc["summary"]["tools_missing"]
    assert_equal "tool_missing", doc["refs"][0]["cause"]
  end

  def test_a_tool_the_repo_has_no_files_for_is_not_missed
    doc = json("`sweep_up`\n", dir: Repos.chores, env: { "PR_LINKS_RQ" => "/nonexistent/rq" })
    assert_equal ["not_found", []], [doc["refs"][0]["cause"], doc["summary"]["tools_missing"]]
  end

  # Read as empty, it would report code that is there as missing.
  def test_an_answer_in_an_unknown_form_is_said_not_read_as_empty
    { "PR_LINKS_TREKR" => ["--refs", "`Widget::Added`"], "PR_LINKS_RQ" => ["Thing", "`Thing`"] }.each do |tool, (asked, body)|
      Dir.mktmpdir do |d|
        stub = script(File.join(d, "tool"), "#!/bin/sh\n[ \"$1\" = #{asked} ] && echo '{\"found\": []}' || exec #{ENV_VARS[tool]} \"$@\"\n")
        out, err, st = run_body("#{body} and `lib/widget.rb`\n", env: { tool => stub })
        assert_equal 1, st
        assert_match(/unresolved \(tool missing\):\n  #{body}: .* answers `#{asked} .*` in a form pr_links does not know \(upgrade/, err)
        assert_includes out, "[`lib/widget.rb`](#{HEAD}"
      end
    end
  end

  def test_rq_runs_with_pr_links_named_as_its_caller
    Dir.mktmpdir do |d|
      log = File.join(d, "caller")
      stub = File.join(d, "rq")
      File.write(stub, "#!/bin/sh\nprintf '%s\\n' \"$RQ_CALLER\" >> #{log}\necho '[]'\n")
      File.chmod(0o755, stub)
      run_body("`Thing#solo`\n", env: { "PR_LINKS_RQ" => stub })
      assert_equal ["pr_links"], File.readlines(log, chomp: true).uniq
    end
  end

  # Each lookup at base costs two calls, and most misses are names from a gem.
  def test_base_is_asked_only_for_names_the_changed_files_held
    Dir.mktmpdir do |d|
      log = File.join(d, "asked")
      stub = script(File.join(d, "trekr"), "#!/bin/sh\necho \"$(git rev-parse HEAD) $*\" >> \"$ASKED\"\nexec #{NO_TREKR} \"$@\"\n")
      run_body("`RecordNotFound` `Relation#pluck` `Widget::Old#legacy` `Old`\n", env: { "PR_LINKS_TREKR" => stub, "ASKED" => log })
      asked = File.readlines(log, chomp: true).grep_v(/--version|--index/)
      base = Repos.git(Repos.widget, "rev-parse", "main")
      assert_equal ["--refs Old --json", "Old --json", "Widget::Old#legacy --json"],
                   asked.select { |l| l.start_with?(base) }.map { |l| l.split(" ", 2).last }.sort
      assert_includes asked, "#{Repos.git(Repos.widget, "rev-parse", "feature")} RecordNotFound --json"
    end
  end

  # --- loud where it was quiet ---

  def test_shallow_clone_says_to_deepen
    _, err, st = run_body("`Widget::Added#fresh`\n", dir: Repos.shallow, args: ["--base", "origin/main"])
    assert_equal 2, st
    assert_match(/no merge-base .* shallow clone: `git fetch --deepen=200`/, err)
    _, err, = run_body("`Widget::Added#fresh`\n", dir: Repos.shallow)
    assert_match(/warning: shallow clone: .*`git fetch --deepen=200`/, err)
  end

  def test_subdirectory_resolves_from_the_repo_root
    body = "`Widget::Added#fresh` and `lib/widget/added.rb`\n"
    from_root, = run_body(body)
    from_lib, err, = run_body(body, dir: File.join(Repos.widget, "lib/widget"))
    assert_equal from_root, from_lib, err
    assert_includes from_lib, "[`lib/widget/added.rb`]"
  end

  def test_paths_with_spaces_and_unicode
    out, = run_body("`dir with space/notes.rb:1` and `café.rb`\n")
    assert_match(%r{\]\(#{BASE}\h+/dir%20with%20space/notes.rb#L1\)}, out)
    assert_match(%r{\]\(#{BASE}\h+/caf%C3%A9.rb\)}, out)
  end

  def test_unresolved_splits_external_from_not_found
    doc = json("`vendor/sub/inner.rb` and `lib/nope.rb`\n")
    assert_equal %w[external vendor/sub], ref(doc, "`vendor/sub/inner.rb`").values_at("cause", "where")
    assert_equal "not_found", ref(doc, "`lib/nope.rb`")["cause"]
  end

  def test_report_names_base_and_head
    _, err, = run_body("x\n")
    assert_match(/^base \h{7} in acme\/widget: merge-base of origin\/main and HEAD\n/, err)
    assert_match(/^head \h{7} in someone\/widget: HEAD\n/, err)
  end

  def test_parenthesized_plain_paths_are_never_silent
    doc = json("see (lib/widget/added.rb:3) and (lib/widget.rb)\n")
    assert_equal "linked", ref(doc, "lib/widget/added.rb:3")["status"]
    plain = ref(doc, "lib/widget.rb")
    assert_equal "left_alone", plain["status"]
    assert_match(/backticks/, plain["reason"])
    assert_equal 1, plain["candidates"].size
  end

  # --- the read-only interface ---

  def test_ndjson_is_one_ref_per_line_then_the_summary
    out, = run_body("`Widget::Added#fresh` and `price`\n", args: ["--ndjson"])
    lines = out.lines.map { |l| JSON.parse(l) }
    assert_equal 3, lines.size
    assert_equal %w[`Widget::Added#fresh` `price`], lines[0..1].map { |r| r["span"]["text"] }
    assert_equal %w[base head summary], lines.last.keys
  end

  def test_json_changes_nothing
    _, err, st = run_body("`Widget::Added#fresh`\n", args: ["--json", "--apply"])
    assert_equal 2, st
    assert_match(/only report; drop --apply/, err)
  end

  # Read as no hunks, a moved line would link to the base as if sure.
  def test_the_users_diff_settings_do_not_matter
    diffs = lambda do
      git = PrLinks::Git.new(Repos.widget)
      base, head = %w[origin/main feature].map { |r| git.rev(r) }
      files = git.changed(base, head)
      [files, files.keys.map { |f| git.hunks(base, head, f) }, git.touched_lines(base, head)]
    end
    plain = diffs.call
    refute_empty plain[1].flatten
    Dir.mktmpdir do |d|
      File.write(File.join(d, "config"), "[diff]\n\texternal = /usr/bin/true\n\tnoprefix = true\n\tinterHunkContext = 50\n[color]\n\tdiff = always\n")
      ENV["GIT_CONFIG_GLOBAL"] = File.join(d, "config")
      assert_equal plain, diffs.call
    ensure
      ENV.delete("GIT_CONFIG_GLOBAL")
    end
  end

  def test_usage_error_exits_2
    _, err, st = Open3.capture3(ENV_VARS, BIN, "1", "--body", "x.md")
    assert_equal 2, st.exitstatus
    assert_match(/usage: pr_links/, err)
  end

  def test_help_documents_every_flag_and_its_examples_parse
    out, _, st = Open3.capture3(BIN, "--help")
    assert_equal 0, st.exitstatus
    %w[--body --pr-json -C --repo --base --head --json --ndjson --explain --apply --allow-unpushed --refresh -n].each do |flag|
      assert_match(/^\s+(-\w, )?#{flag}\b.* {2,}\S/, out, "#{flag} has no description")
    end
    assert_match(/^Exit codes:\n  0 .*\n  1 .*\n(.*\n)*?  2 /, out)
    assert_match(/HEAD~/, out)
    examples = out[/^Examples:\n((?:  .*\n)+)/, 1].lines
    refute_empty examples
    examples.each { |l| PrLinks::CLI.parse(l[/pr_links.*/].split.drop(1)) }
  end
end
