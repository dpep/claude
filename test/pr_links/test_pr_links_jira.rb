# frozen_string_literal: true

# JIRA tickets: which keys are tickets, where they link, and how projects are learned.

require_relative "repos"

class PrLinksJiraTest < Minitest::Test
  include PrLinksHelper

  SITE = "https://acme.atlassian.net"

  # gh serves one PR and the merged ones; acli is logged in to acme, which has PROJ, OPS and PROJ-1.
  GH = <<~'SH'
    #!/bin/sh
    echo "$*" >> "$STUB/gh.log"
    case "$1 $2" in
      "pr view") ruby -EUTF-8 -rjson -e 'm = JSON.parse(File.read(ARGV[0])); m["body"] = File.read(ARGV[1]); puts JSON.generate(m)' "$STUB/meta.json" "$STUB/body" ;;
      "pr list") ruby -rjson -e 'puts JSON.generate([{ "author" => { "is_bot" => ENV["BOT"] == "1" }, "body" => File.read(ARGV[0]) }])' "$STUB/merged" ;;
      "pr edit") cat > "$STUB/body" ;;
    esac
  SH
  ACLI = <<~'SH'
    #!/bin/sh
    echo "$*" >> "$STUB/acli.log"
    case "$*" in
      "jira auth status") echo "Site: acme.atlassian.net" ;;
      "jira project list"*) echo '[{"key":"PROJ"},{"key":"OPS"}]' ;;
      "jira workitem view "*-1" "*) echo '{}' ;;
      *) echo "Issue does not exist or you do not have permission to see it." >&2; exit 1 ;;
    esac
  SH

  def setup
    @dir = Dir.mktmpdir
    repo = Repos.widget
    write("gh", GH)
    write("acli", ACLI)
    write("merged", "")
    write("meta.json", JSON.generate("baseRefOid" => Repos.git(repo, "rev-parse", "origin/main"), "headRefOid" => Repos.git(repo, "rev-parse", "feature"),
                                     "headRepository" => { "name" => "widget" }, "headRepositoryOwner" => { "login" => "someone" }))
    @env = ENV_VARS.merge("PATH" => "#{@dir}:#{ENV["PATH"]}", "STUB" => @dir, "XDG_CONFIG_HOME" => @dir, "XDG_STATE_HOME" => @dir)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def write(name, text)
    return script(File.join(@dir, name), text) if %w[gh acli].include?(name)

    File.write(File.join(@dir, name), text)
  end

  def read(name)
    File.read(File.join(@dir, name))
  end

  def run_bin(*args, env: {})
    out, err, st = Open3.capture3(@env.merge(env), BIN, *args, chdir: Repos.widget)
    [out, err, st.exitstatus]
  end

  def link(body, *args, **kw)
    write("body", body)
    out, err, st = run_bin("acme/widget#7", *args, **kw)
    assert_includes [0, 1], st, err
    [out, err]
  end

  def with_acli
    { "PR_LINKS_ACLI" => File.join(@dir, "acli") }
  end

  def know(*projects, scope: "acme/widget", site: SITE)
    _, err, st = run_bin("jira", site, *projects, "--for", scope)
    assert_equal 0, st, err
  end

  def test_only_whole_keys_of_known_projects_link
    know("PROJ")
    plain = "UTF-8 SHA-256 XPROJ-1 PROJ-1-fix a/PROJ-1 PROJ-01 #PROJ-1 PROJ-1.rb https://x.test/PROJ-1 `UTF-8`\n\n```\nPROJ-1\n```\n"
    assert_equal plain, link(plain)[0]
    tied = ->(k) { "[#{k}](#{SITE}/browse/#{k.delete("`")})" }
    out, = link("Fixes PROJ-1. `PROJ-2`, (PROJ-3) [PROJ-4] PROJ-5: x, [PROJ-6](https://x.test)\n")
    assert_equal "Fixes #{tied["PROJ-1"]}. #{tied["`PROJ-2`"]}, (#{tied["PROJ-3"]}) [#{tied["PROJ-4"]}] #{tied["PROJ-5"]}: x, [PROJ-6](https://x.test)\n", out
  end

  def test_a_rerun_changes_nothing
    know("PROJ")
    out, = link("PROJ-1, [PROJ-2], `PROJ-3`\n")
    assert_equal out, link(out)[0]
  end

  def test_searches_merged_prs_once_then_learns_from_the_prs_it_applies_to
    write("merged", "See #{SITE}/browse/PROJ-9 and https://issues.example.org/jira/browse/CORE-12?x=1")
    assert_equal "[PROJ-1](#{SITE}/browse/PROJ-1) [CORE-2](https://issues.example.org/jira/browse/CORE-2)\n", link("PROJ-1 CORE-2\n")[0]
    state = JSON.parse(read("pr_links/jira.json"))
    state["scanned"]["acme/widget"] = "2020-01-01T00:00:00Z"
    write("pr_links/jira.json", JSON.generate(state))
    assert_equal "OPS-1\n", link("OPS-1\n")[0]
    link("#{SITE}/browse/OPS-2\n", "--apply")
    assert_match(/browse/, link("OPS-1\n")[0])
    assert_equal 1, read("gh.log").scan("pr list").size, "however long ago"
    assert_match(/^pr list .*--state merged/, read("gh.log"))
    assert_match(/jira   acme\/widget: learned .*acme.atlassian.net: PROJ/, run_bin("log")[0])
  end

  def test_bots_and_code_teach_nothing
    write("merged", "Release notes: #{SITE}/browse/PROJ-9")
    assert_equal "PROJ-1\n", link("PROJ-1\n", env: { "BOT" => "1" })[0]
    body = "`#{SITE}/browse/PROJ-1`\n\n```\n#{SITE}/browse/PROJ-1\n```\n\nPROJ-1\n"
    assert_equal body, link(body)[0]
  end

  def test_parallel_runs_keep_what_each_learned
    names = ("A".."J").map { |c| "K#{c}" }
    names.map { |n| Thread.new { know(n) } }.each(&:join)
    assert_equal "acme/widget: #{SITE} #{names.join(" ")}\n", run_bin("jira")[0]
  end

  def test_no_key_means_no_lookup
    link("`Widget::Added#fresh`\n", env: with_acli)
    refute_match(/pr list/, read("gh.log"))
    refute File.exist?(File.join(@dir, "acli.log"))
  end

  def test_a_url_in_the_pr_is_remembered_only_when_applied
    body = "PROJ-1, like #{SITE}/browse/PROJ-2\n"
    assert_match(/\A\[PROJ-1\]\(#{SITE}/, link(body)[0])
    assert_equal "PROJ-1\n", link("PROJ-1\n")[0], "someone else's PR teaches nothing"
    link(body, "--apply")
    assert_match(/\A\[PROJ-1\]\(#{SITE}/, link("PROJ-1\n")[0])
  end

  def test_acli_lists_the_projects_of_a_site_the_repo_uses
    assert_equal "OPS-1\n", link("OPS-1\n", env: with_acli)[0], "nothing ties this repo to acli's site"
    know
    assert_equal "[OPS-1](#{SITE}/browse/OPS-1) UTF-8\n", link("OPS-1 UTF-8\n", env: with_acli)[0]
    link("OPS-1\n", env: with_acli)
    assert_equal 1, read("acli.log").scan("project list").size
  end

  def test_a_project_list_that_fails_once_is_asked_for_again
    know
    write("acli", ACLI.sub('"jira project list"*) ', '"jira project list"*) [ -f "$STUB/failed" ] || { touch "$STUB/failed"; exit 1; }; '))
    assert_equal "[OPS-1](#{SITE}/browse/OPS-1)\n", link("OPS-1\n", env: with_acli)[0]
  end

  def test_acli_catches_a_ticket_that_does_not_exist
    know("PROJ")
    out, err = link("PROJ-1 PROJ-99\n", env: with_acli)
    assert_equal "[PROJ-1](#{SITE}/browse/PROJ-1) PROJ-99\n", out
    assert_includes err, "PROJ-99: #{SITE} has no ticket PROJ-99"
  end

  def test_acli_trouble_does_not_block_links
    know("PROJ")
    write("acli", "#!/bin/sh\n[ \"$2\" = auth ] && echo acme.atlassian.net && exit 0\necho 'rate limited' >&2; exit 1\n")
    assert_equal "[PROJ-1](#{SITE}/browse/PROJ-1) OPS-1\n", link("PROJ-1 OPS-1\n", env: with_acli)[0]
  end

  def test_what_one_repo_knows_stays_there_unless_said_for_the_owner
    know("PROJ", scope: "acme/secret")
    assert_equal "PROJ-1\n", link("PROJ-1\n")[0]
    know("PROJ", scope: "acme")
    assert_match(/browse/, link("PROJ-1\n")[0])
  end

  def test_a_project_on_two_sites_is_ambiguous
    know("PROJ")
    know("PROJ", scope: "acme", site: "zeta.atlassian.net")
    out, err = link("PROJ-1\n")
    assert_equal "PROJ-1\n", out
    assert_match(/PROJ is a project on 2 JIRA sites\n.*acme.*\n.*zeta/, err)
  end

  def test_a_removed_project_stays_gone_until_added_again
    write("merged", "#{SITE}/browse/PROJ-9 #{SITE}/browse/OPS-9")
    link("PROJ-1\n")
    know("PROJ", "--remove")
    run_bin("jira", "--refresh", "--for", "acme/widget", env: with_acli)
    assert_equal "PROJ-1 [OPS-1](#{SITE}/browse/OPS-1)\n", link("PROJ-1 OPS-1\n", env: with_acli)[0], "neither the PRs nor acli bring it back"
    know("PROJ")
    assert_match(/browse/, link("PROJ-1\n")[0])
    know("--remove")
    assert_equal "PROJ-1\n", link("PROJ-1\n")[0], "the whole site"
    know("PROJ")
    assert_match(/browse/, link("PROJ-1\n")[0])
  end

  def test_refresh_reads_acli_and_the_merged_prs_again
    know("PROJ")
    link("NEW-1\n", env: with_acli)
    write("acli", ACLI.sub('{"key":"OPS"}', '{"key":"NEW"}'))
    write("merged", "https://zeta.atlassian.net/browse/ZED-1")
    assert_equal "NEW-1 ZED-1\n", link("NEW-1 ZED-1\n", env: with_acli)[0]
    _, err, st = run_bin("jira", "--refresh", "--for", "acme/widget", env: with_acli)
    assert_equal [0, ""], [st, err]
    assert_match(/\A\[NEW-1\].* \[ZED-1\]/, link("NEW-1 ZED-1\n", env: with_acli)[0])
    write("acli", ACLI.sub("project list", "project nope"))
    assert_match(/could not list the projects of #{SITE}/, run_bin("jira", "--refresh", env: with_acli)[1])
    _, err, = run_bin("jira", "--refresh")
    assert_match(/acli is not logged in/, err)
  end

  def test_a_state_file_of_the_wrong_shape_is_no_trouble
    FileUtils.mkdir_p(File.join(@dir, "pr_links"))
    ['{"known":{"acme/widget":["PROJ"]}}', %({"known":{"acme/widget":{"#{SITE}":null}}}), %({"acli":{"#{SITE}":3}}), '{"ignored":[]}'].each do |text|
      write("pr_links/jira.json", text)
      assert_equal "PROJ-1\n", link("PROJ-1\n")[0], text
      know("PROJ")
      assert_match(/browse/, link("PROJ-1\n", env: with_acli)[0], text)
    end
  end

  def test_the_locale_does_not_matter
    know("PROJ")
    write("acli", "#!/bin/sh\necho '✓ acme.atlassian.net'\n")
    assert_equal "— [PROJ-1](#{SITE}/browse/PROJ-1)\n", link("— PROJ-1\n", env: with_acli.merge("LC_ALL" => "C"))[0].force_encoding("UTF-8")
  end

  def test_the_jira_command
    assert_equal "no JIRA projects known yet\n", run_bin("jira")[0]
    know("PROJ", "OPS")
    assert_equal "acme/widget: #{SITE} OPS PROJ\n", run_bin("jira")[0]
    [%w[jira acme.atlassian.net PROJ], %w[jira acme.atlassian.net proj --for acme], %w[jira nonsense PROJ --for acme], %w[7 --for acme]].each do |args|
      assert_equal 2, run_bin(*args)[2], args.join(" ")
    end
  end
end
