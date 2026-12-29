# frozen_string_literal: true

# What the real trekr and rq find, in small synthetic repos (../repos.rb).

require_relative "../stub_pr"

class PrLinksSymbolsTest < Minitest::Test
  include PrLinksBody

  def test_rust_trait_impls_are_ambiguous
    out, err, = run_body("`Thing#go` and `Thing#solo`\n")
    refute_match(/\[`Thing#go`\]/, out)
    assert_match(%r{\[`Thing#solo`\]\(#{BASE}\h+/src.rs#L7\)}, out)
    assert_match(/`Thing#go`: rq: Thing#go is declared 2 times.*\n.*src.rs#L4.*\n.*src.rs#L5/, err)
  end

  def test_python_variables_and_keyword_arguments
    url = "https://github.com/acme/press/blob/#{Repos.git(Repos.press, "rev-parse", "main")}/press.py"
    doc = json("[`roller`](#{url}#L6) [`roller`](#{url}#L8) [`roller`](#{url}#L10) `color=`\n", dir: Repos.press)
    assert_equal %w[existing_ok existing_ok existing_wrong left_alone], doc["refs"].map { |r| r["status"] }
  end

  def test_plain_word_is_reported_not_linked
    doc = json("the `price` column, `price()`, `#price`, `fresh_start`\n")
    word = ref(doc, "`price`")
    assert_equal "ambiguous", word["status"]
    assert_nil word["chosen"]
    assert_equal ["lib/widget.rb"], word["candidates"].map { |c| c["path"] }
    %w[`price()` `#price` `fresh_start`].each { |t| assert_equal "linked", ref(doc, t)["status"], t }
  end

  def test_existing_link_checks_owner_and_whole_range
    sha = Repos.git(Repos.widget, "rev-parse", "--short=7", "origin/main")
    url = "#{BASE}#{sha}/lib/widget.rb"
    body = <<~MD
      A [`Widget::Item#render`](#{url}#L11) owner-wrong.
      F [`price`](#{url}#L18-L21) range holds the def.
      R [`price`](#{url}#L22-L24) range past the def.
      H [`Widget::Item#price`](#{url}?plain=1#L5) plain.
      C [`Widget::Base#build`](#{url}#L5#L9) doubled.
      I [`price`](https://github.com/acme/widget/blob/main/lib/widget.rb#L19) branch.
    MD
    doc = json(body)
    by = doc["refs"].map { |r| [r["span"]["text"][/\[(.*?)\]/, 1], r] }
    a = by[0][1]
    assert_equal "existing_wrong", a["status"]
    assert_equal "#{url}#L15", a["chosen"]["url"]
    assert_equal "existing_ok", by[1][1]["status"]
    assert_equal "existing_wrong", by[2][1]["status"]
    assert_nil by[2][1]["chosen"], "a range is never shrunk"
    assert_equal "#{url}?plain=1#L19", by[3][1]["chosen"]["url"]
    assert_equal "existing_wrong", by[4][1]["status"]
    assert_equal "existing_unpinned", by[5][1]["status"]
  end

  def test_rerun_on_own_output_changes_nothing
    input = File.binread(File.join(__dir__, "../fixtures/md/md1.md"))
    once, = run_body(input)
    twice, err, = run_body(once)
    assert_equal once, twice, err
  end

  def test_unpushed_head_is_loud_and_apply_refuses
    Dir.mktmpdir do |d|
      body = File.join(d, "b.md")
      File.write(body, "`Widget::Local#here`\n")
      args = ["--body", body, "-C", Repos.widget, "--head", "local"]
      doc = JSON.parse(Open3.capture3(ENV_VARS, BIN, *args, "--json")[0])
      assert_equal false, doc["head"]["pushed"]
      assert_equal 1, doc["summary"]["exit"]
      _, err, st = Open3.capture3(ENV_VARS, BIN, *args, "--apply")
      assert_equal 1, st.exitstatus
      assert_match(/not applied: head \h+ is on no remote/, err)
      assert_equal "`Widget::Local#here`\n", File.read(body)
      Open3.capture3(ENV_VARS, BIN, *args, "--apply", "--allow-unpushed")
      assert_match(/\[`Widget::Local#here`\]/, File.read(body))
    end
  end

  def test_linked_report_is_deduped
    _, err, = run_body("#{"`Widget::Added#fresh` " * 5}\n")
    assert_match(/  `Widget::Added#fresh` -> \S+ \(x5\)\n/, err)
    assert_equal 1, err.scan("`Widget::Added#fresh` ->").size
  end

  def test_bare_names_outside_touched_files_are_reported
    doc = json("`untouched_helper` and `generic`\n")
    assert_equal %w[unresolved not_found], ref(doc, "`untouched_helper`").values_at("status", "cause")
    generic = ref(doc, "`generic`")
    assert_equal "left_alone", generic["status"]
    assert_match(/plain word/, generic["reason"])
  end

  def test_json_shape
    doc = json("`Widget::Added#fresh` [`price`](https://github.com/acme/widget/blob/main/lib/widget.rb#L19)\n")
    assert_equal %w[base head refs summary], doc.keys
    assert_equal %w[sha short repo from pushed], doc["base"].keys
    assert_equal %w[span shape query status cause reason where candidates chosen existing], doc["refs"][0].keys
    assert_equal %w[line col text], doc["refs"][0]["span"].keys
    assert_equal %w[url repo sha side path line end_line tool evidence owner], doc["refs"][0]["chosen"].keys
    assert_equal %w[url repo rev path line end_line], doc["refs"][1]["existing"].keys
    assert_equal %w[refs linked ambiguous unresolved left_alone existing_ok existing_wrong existing_stale existing_unpinned
                    tools_missing warnings exit], doc["summary"].keys
  end

  def test_an_inherited_core_method_links_to_the_page_that_documents_it
    doc = json("`Hash#map` `File.read` `Widget::Item.new` `IPAddr.new` `Widget::Item#to_s`\n")
    urls = doc["refs"].map { |r| r["chosen"]&.fetch("url")&.sub(%r{.*/en/[\d.]+/}, "") }
    assert_equal ["Enumerable.html#method-i-map", "IO.html#method-c-read", "Class.html#method-i-new", "IPAddr.html#method-c-new", nil], urls
  end

  def test_a_class_of_the_repo_that_shares_a_core_name_is_not_assumed
    doc = json("`Set` `Set#size` `Set#polish` `Set#inspect` `Chores::Set` `Broom`\n", dir: Repos.chores)
    assert_equal ["ambiguous", "https://docs.ruby-lang.org", "https://github.com", "ambiguous", "https://github.com", "https://github.com"],
                 (doc["refs"].map { |r| r["chosen"] ? r["chosen"]["url"][%r{\Ahttps://[^/]+}] : r["status"] })
  end

  # trekr reads them; rq answers that they hold nothing.
  def test_a_method_in_a_rake_task_or_a_gemspec_is_found
    doc = json("`sweep_up` and `version_of`\n", dir: Repos.chores)
    assert_equal ["lib/tasks/sweep.rake", "chores.gemspec"], doc["refs"].map { |r| r["chosen"]&.fetch("path") }
  end

  def test_explain_shows_every_candidate_and_stdin_is_a_body
    out, err, st = Open3.capture3(ENV_VARS, BIN, "-C", Repos.widget, "--explain", stdin_data: "`Thing#go`\n")
    assert_equal [1, "`Thing#go`\n"], [st.exitstatus, out]
    assert_match(/^`Thing#go` \(line 1, col 1\): owner_method, ambiguous\n  reason: .*\n  - rq head Thing \S+src.rs#L4\n      "impl A for Thing/, err)
  end

  # The senior tester's markdown repros, byte for byte.
  %w[md1 md1crlf s1 h1 bom].each do |name|
    define_method("test_markdown_#{name}") do
      input = File.binread(File.join(__dir__, "../fixtures/md/#{name}.md"))
      out, err, = run_body(input)
      expected = File.join(__dir__, "../expected/md/#{name}.md")
      File.binwrite(expected, out) if ENV["UPDATE_GOLDEN"]
      assert_equal File.binread(expected), out.b, "#{name} (UPDATE_GOLDEN=1)\n#{err}"
    end
  end
end

class PrLinksLiveHookTest < Minitest::Test
  include PrLinksStubPr

  def test_hook_does_not_ask_for_what_it_fixed
    wrong = "[`Widget::Added#fresh`](https://github.com/someone/widget/blob/#{Repos.git(@repo, "rev-parse", "feature")}/lib/widget/added.rb#L1)\n"
    self.body = wrong
    assert_match(/can link 1 reference/, hook("gh pr create --fill"))
    auto("on")
    context = hook("gh pr create --fill")
    assert_match(%r{\[`Widget::Added#fresh`\]\(\S+/lib/widget/added.rb#L3\)}, body)
    refute_match(/settle/, context)
  end
end
