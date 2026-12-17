# frozen_string_literal: true

require_relative "repos"

# A `gh` that serves one PR of the widget repo, and what runs pr_links against it.
module PrLinksStubPr
  include PrLinksHelper

  URL = "https://github.com/acme/widget/pull/7"
  LINKED = %r{\[`lib/widget/added.rb:3`\]\(https://github.com/someone/widget/blob/\h+/lib/widget/added.rb#L3\)}.freeze

  # Serves and records the PR's body in files.
  GH = <<~'SH'
    #!/bin/sh
    echo "$*" >> "$GH_DIR/log"
    if [ "$1 $2" = "$GH_SLOW" ]; then sleep "$GH_SECONDS" & echo $! > "$GH_DIR/pid"; wait; fi
    case "$1 $2" in
      "pr view")
        if [ "$3 $5" != "7 acme/widget" ]; then echo "no such PR" >&2; exit 1; fi
        ruby -EUTF-8 -rjson -e 'm = JSON.parse(File.read(ARGV[0])); m["body"] = File.read(ARGV[1]); puts JSON.generate(m)' "$GH_DIR/meta.json" "$GH_DIR/body" ;;
      "pr edit") cat > "$GH_DIR/body" ;;
      *) echo "unexpected: $*" >&2; exit 1 ;;
    esac
  SH

  def setup
    @dir = Dir.mktmpdir
    @repo = Repos.widget
    script(File.join(@dir, "gh"), GH)
    File.write(File.join(@dir, "meta.json"), JSON.generate(
                                               "baseRefOid" => Repos.git(@repo, "rev-parse", "origin/main"),
                                               "headRefOid" => Repos.git(@repo, "rev-parse", "feature"),
                                               "headRepository" => { "name" => "widget" }, "headRepositoryOwner" => { "login" => "someone" }
                                             ))
    self.body = "`lib/widget/added.rb:3`\n"
    @env = ENV_VARS.merge("PATH" => "#{@dir}:#{ENV["PATH"]}", "GH_DIR" => @dir,
                          "XDG_CONFIG_HOME" => @dir, "XDG_STATE_HOME" => @dir)
    @no_rq = rq_listing({}) # the suite's own index lists the test repos
  end

  # The environment for an rq that has indexed these checkouts: {OWNER/NAME => directory}.
  def rq_listing(checkouts)
    rows = checkouts.map { |repo, dir| { "repo" => "github.com/#{repo}", "root" => dir } }
    rq = File.join(@dir, "rq")
    script(rq, <<~SH)
      #!/bin/sh
      if [ "$1 $2" = "--status --json" ]; then echo '#{JSON.generate(rows)}'; else echo '[]'; fi
    SH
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
end
