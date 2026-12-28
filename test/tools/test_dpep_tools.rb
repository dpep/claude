# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../../plugins/tools/lib/dpep_tools"

# The real script against a fake `claude` and `brew`; brew records its calls.
class DpepToolsTest < Minitest::Test
  BIN = File.expand_path("../../plugins/tools/bin/dpep-tools", __dir__)

  def setup
    @root = File.realpath(Dir.mktmpdir)
    @bin = dir("bin")
    @data = dir("data")
    declare("trekr", "inkling")
    exe("claude", %(cat '#{@root}/plugins.json'))
    brew
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def dir(name)
    File.join(@root, name).tap { |d| FileUtils.mkdir_p(d) }
  end

  def exe(path, body)
    file = File.expand_path(path, @bin)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, file)
  end

  def declare(*bins, enabled: true)
    rows = bins.map { |b| { bin: b, formula: b, crate: b, without: "#{b} is off" } }
    File.write(File.join(dir("plugin"), "dpep-tools.json"), JSON.generate(tools: rows))
    File.write("#{@root}/plugins.json", JSON.generate([{ id: "p@m", enabled: enabled, installPath: "#{@root}/plugin" }]))
  end

  # `info` reports `version`, outdated or not; the named commands print `error` and fail.
  def brew(version: "1.0", outdated: false, failing: [], error: "Error: nope")
    info = JSON.generate(formulae: [{ versions: { stable: version }, outdated: outdated }])
    fail_when = failing.map { |c| %([ "$1" = #{c} ] && { echo '#{error}'; exit 1; }) }.join("\n")
    exe("brew", <<~SH)
      [ "$1" = info ] && { echo '#{info}'; exit 0; }
      echo "$*" >> '#{@root}/calls'
      #{fail_when}
      exit 0
    SH
  end

  def brewed(bin)
    exe("#{@root}/Cellar/#{bin}/1.0/bin/#{bin}", "exit 0")
    FileUtils.ln_sf("#{@root}/Cellar/#{bin}/1.0/bin/#{bin}", "#{@bin}/#{bin}")
  end

  def env(auto: false)
    { "PATH" => "#{@bin}:#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin", "HOME" => dir("home"),
      "CLAUDE_PLUGIN_DATA" => @data, "DPEP_TOOLS_BREW_BINS" => dir("prefix"),
      "CLAUDE_PLUGIN_OPTION_AUTO_INSTALL" => auto.to_s }
  end

  def tools(*args, auto: false)
    out, status = Open3.capture2e(env(auto: auto), RbConfig.ruby, BIN, *args)
    [out, status.exitstatus]
  end

  def hook(auto: false)
    out, code = tools("hook", auto: auto)
    assert_equal 0, code
    out.empty? ? nil : JSON.parse(out)
  end

  def calls
    File.exist?("#{@root}/calls") ? File.readlines("#{@root}/calls", chomp: true) : []
  end

  def record(bin)
    JSON.parse(File.read("#{@data}/state.json")).fetch(bin)
  end

  # Lets a tool's next attempt happen now.
  def make_due(bin, since: nil)
    state = JSON.parse(File.read("#{@data}/state.json"))
    state[bin]["next"] = 0
    state[bin]["since"] = since if since
    File.write("#{@data}/state.json", JSON.generate(state))
  end

  def log
    File.readlines("#{@data}/log.jsonl").map { |l| JSON.parse(l) }
  end

  def test_off_by_default_it_advises_and_never_runs_brew
    out = hook
    assert_includes out["systemMessage"], "brew install dpep/tools/trekr"
    assert_includes out.dig("hookSpecificOutput", "additionalContext"), "dpep-tools install trekr"
    assert_empty calls
  end

  def test_the_user_hears_of_a_problem_once_and_claude_every_time
    hook
    again = hook
    refute again.key?("systemMessage")
    assert_includes again.dig("hookSpecificOutput", "additionalContext"), "trekr is not installed"
  end

  def test_silent_when_everything_is_installed
    brewed("trekr")
    brewed("inkling")
    assert_nil hook
  end

  def test_a_disabled_plugins_tools_are_ignored
    declare("trekr", enabled: false)
    assert_nil hook
  end

  def test_turned_on_the_hook_installs_in_the_background
    out = hook(auto: true)
    assert_includes out["systemMessage"], "Installing it in the background"
    deadline = Time.now + 15
    sleep 0.05 until File.exist?("#{@data}/state.json") && calls.size == 3 || Time.now > deadline
    assert_equal ["update --quiet", "install dpep/tools/trekr", "install dpep/tools/inkling"], calls
  end

  def test_a_brew_tool_is_upgraded_only_when_outdated_and_checked_daily
    declare("trekr")
    brewed("trekr")
    tools("work")
    assert_equal ["update --quiet"], calls
    tools("work")
    assert_equal 1, calls.size, "not due again for a day"

    brew(version: "1.1", outdated: true)
    make_due("trekr")
    tools("work")
    assert_equal "upgrade dpep/tools/trekr", calls.last
    assert_equal ["upgrade", "ok"], log.last.values_at("action", "result")
  end

  def test_an_install_homebrew_does_not_own_is_left_alone
    declare("trekr")
    exe("#{@root}/checkout/trekr", "exit 0")
    FileUtils.ln_s("#{@root}/checkout/trekr", "#{@bin}/trekr")
    tools("work")
    tools("install", "trekr")
    assert_empty calls
  end

  def test_an_installed_tool_off_path_gets_the_line_to_add_not_a_reinstall
    declare("trekr")
    exe("#{@root}/home/.cargo/bin/trekr", "exit 0")
    assert_includes hook(auto: true)["systemMessage"], 'export PATH="$HOME/.cargo/bin:$PATH"'
    tools("work")
    assert_empty calls
  end

  def test_a_broken_install_is_retried_once_then_paused_until_a_new_version
    declare("trekr")
    brew(failing: ["install"], error: "Error: does not compile")
    tools("work")
    refute record("trekr")["paused"]
    make_due("trekr")
    tools("work")
    assert record("trekr")["paused"]
    assert_includes hook(auto: true)["systemMessage"], "does not compile"

    make_due("trekr")
    tools("work")
    assert_equal 2, calls.grep(/install/).size, "same version: still paused"

    brew(version: "1.1")
    make_due("trekr")
    tools("work")
    assert_equal 3, calls.grep(/install/).size
    refute record("trekr").key?("reason")
  end

  def test_asking_for_an_install_overrides_a_pause_and_the_setting
    declare("trekr")
    brew(failing: ["install"])
    2.times { assert_equal 1, tools("install", "trekr").last }
    assert record("trekr")["paused"]
    brew
    assert_equal ["trekr: ok\n", 0], tools("install", "trekr")
  end

  def test_a_network_failure_keeps_retrying_and_warns_only_after_days
    declare("trekr")
    brew(failing: ["update"], error: "curl: (6) Could not resolve host: github.com")
    3.times do
      tools("work")
      refute record("trekr")["paused"]
      make_due("trekr")
    end
    refute_includes calls.join, "install"
    refute_includes hook(auto: true)["systemMessage"], "failing"

    make_due("trekr", since: Time.now.to_i - 4 * DpepTools::DAY)
    assert_includes hook(auto: true)["systemMessage"], "failing for days"
  end

  def test_one_tools_failure_does_not_stop_the_others
    exe("brew", <<~SH)
      echo "$*" >> '#{@root}/calls'
      [ "$2" = dpep/tools/trekr ] && { echo 'Error: bad'; exit 1; }
      exit 0
    SH
    tools("work")
    assert_includes calls, "install dpep/tools/inkling"
    assert_equal "broken", record("trekr")["kind"]
  end

  def test_only_one_worker_runs_at_a_time
    store = DpepTools::Store.new(env)
    store.lock { tools("work") }
    assert_empty calls
  end

  def test_a_declaration_cannot_name_another_tap_or_an_option
    ["evil/tap/x", "--force", "x; rm"].each do |name|
      assert_nil DpepTools::Tool.parse("bin" => "x", "formula" => name), name
    end
  end

  def test_backoff_is_an_hour_then_a_day
    first = DpepTools::Record.failure({}, "curl: (28) timed out", nil, 0)
    second = DpepTools::Record.failure(first, "curl: (28) timed out", nil, 0)
    assert_equal [DpepTools::HOUR, DpepTools::DAY], [first["next"], second["next"]]
  end

  def test_what_counts_as_transient
    { "Error: Another `brew update` process is already running." => "transient",
      "curl: (22) The requested URL returned error: 503" => "transient",
      "curl: (22) The requested URL returned error: 404" => "broken",
      "Error: No available formula" => "broken" }.each do |output, kind|
      assert_equal kind, DpepTools::Record.failure({}, output, nil, 0)["kind"], output
    end
  end
end
