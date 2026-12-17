# frozen_string_literal: true

module PrLinks
  # Claude Code's PostToolUse (Bash) hook: after `gh pr create`, or a `gh pr edit`
  # that sets the body, link the PR and tell Claude which refs need a decision.
  module Hook
    # The `if` patterns in hooks.json are best-effort, so the command is checked here too.
    GH_PR = /(?:^|[;&|(])\s*(?:\w+=\S*\s+)*gh\s+pr\s+(create|edit)\b/.freeze
    SETS_BODY = /\s(?:-b|-F|--body|--body-file)\b/.freeze
    # gh prints the PR it touched on a line of its own.
    PR_URL = %r{^https://github\.com/([\w.-]+/[\w.-]+)/pull/\d+$}.freeze
    LIMIT = 4000
    TIMEOUT = 300 # seconds per PR: a huge repo ends with a logged error, not a run nobody is waiting for

    module_function

    def run(stdin, stdout)
      payload = JSON.parse(stdin.read)
      return unless touches_body?(payload.dig("tool_input", "command").to_s)

      response = payload["tool_response"]
      urls = response.is_a?(Hash) ? response["stdout"].to_s.lines.map(&:chomp).grep(PR_URL).uniq : []
      Log.write("hook", "skipped" => "no PR URL in the command's output") if urls.empty?
      Dir.chdir(payload["cwd"]) if File.directory?(payload["cwd"].to_s)
      say(stdout, urls.map { |url| link(url) }.compact.join("\n\n"))
    rescue StandardError => e
      Log.write("hook", "error" => "#{e.class}: #{e.message}", "trace" => Array(e.backtrace).first(5))
    end

    # A title or label edit is no reason to rewrite a description, which may be someone else's.
    def touches_body?(command)
      verbs = command.scan(GH_PR).flatten
      verbs.include?("create") || (verbs.include?("edit") && command.match?(SETS_BODY))
    end

    def link(url)
      mode = Settings.mode(url[PR_URL, 1])
      if mode == "off"
        Log.write("hook", "pr" => url, "skipped" => "auto is off")
        return
      end
      report = StringIO.new
      note = {}
      code = CLI.main([url, *("--apply" if mode == "on"), "--timeout", TIMEOUT.to_s], stdin: StringIO.new, stdout: StringIO.new, stderr: report, via: "hook", note: note)
      return outside(url, mode) if note["outside"]
      return "pr_links could not link #{url}: #{report.string.strip}" if code == 2

      review = to_review(report.string)
      linked = note["counts"]["linked"]
      [
        ("pr_links added links to the description of #{url}. Start from the live body, not a local draft, for any further edit." if note["applied"]),
        ("pr_links can link #{linked} reference(s) in #{url}: `pr_links #{url} --apply`. `pr_links auto on` makes this automatic; " \
         "`pr_links auto off` stops this message. Ask the user before changing that setting." if mode == "report" && linked.positive?),
        ("References in #{url} that pr_links left for you to settle:\n#{review}" unless review.empty?)
      ].compact.join("\n\n").yield_self { |s| s unless s.empty? }
    end

    def outside(url, mode)
      "pr_links did not look at #{url}: it reads the code from a checkout of #{url[PR_URL, 1]}; #{Dir.pwd} is not one, and it knows of no other. " \
        "If there is one on this machine, run `pr_links #{url}#{" --apply" if mode == "on"} -C DIR` with its path, which it will remember. " \
        "If not, do not clone one for this; tell the user the references were not linked."
    end

    # The report without what needs no decision: links made, refs left alone.
    def to_review(report)
      report.split(/^(?=\S)/).reject { |s| s.match?(/\A(?:linked:|left alone|existing links verified|base |head |reading the code in |applied to )/) }.join.strip
    end

    def say(stdout, context)
      return if context.empty?

      context = "#{context[0, LIMIT]}\n(cut short; run pr_links on the PR for the rest)" if context.size > LIMIT
      stdout.puts JSON.generate("hookSpecificOutput" => { "hookEventName" => "PostToolUse", "additionalContext" => context })
    end
  end
end
