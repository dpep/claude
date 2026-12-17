# frozen_string_literal: true

module PrLinks
  module CLI
    module_function

    HELP = <<~HELP
      usage: pr_links [SOURCE] [options]
             pr_links cops [GEM[@VERSION] | DIR]... [--refresh]
             pr_links auto [on|report|off [OWNER[/REPO]]]
             pr_links jira [SITE [PROJECT]... --for OWNER[/REPO] [--remove]]
             pr_links jira --refresh [--for OWNER/REPO]
             pr_links log [-n N]

      Find the code references in a PR description (backticked paths, constants,
      Owner#method / Owner.method / Mod::fn names, bare method names, path:line
      tokens, RuboCop cops, and existing GitHub links), resolve each with trekr
      (Ruby) or rq (everything else), and link it to a permalink pinned at a
      commit sha. JIRA tickets (PROJ-123) link to their site.

      Source (one of):
        PR                an open PR: its URL (https:// optional), OWNER/REPO#N, REPO#N, or N
        --body FILE       a draft body, linked against the local checkout
        --pr-json FILE    a saved `gh pr view --json body,baseRefOid,headRefOid,headRepository`
        -                 stdin, the default when piped: a PR as above, else a draft body

      Run it from a checkout of the PR's repo, on any branch, or name one with -C: it
      reads the code there, and never clones. One of the checkout's remotes must be the
      PR's repo; REPO#N and N take the owner from them. Elsewhere, it uses the checkout
      it last saw the repo in, or one rq has indexed, and says which; it may fetch the
      PR's commits into it, but leaves its branches and files alone.

      Options:
        --apply           save the links: edit the PR's description, or FILE (--body)
        -C DIR            the checkout (any directory in it); default: the current directory,
                          then a known checkout of the PR's repo
        --repo REPO       the base repo as OWNER/NAME, for a bare N, --body or --pr-json;
                          default: from the checkout's remotes
        --base REV        (--body) the base: any rev, e.g. origin/main, v1.2, HEAD~3;
                          default: origin/HEAD. Links go to merge-base(REV, head).
        --head REV        (--body) the head commit; default HEAD
        -j, --json        report every ref as one JSON document; changes nothing
        -J, --ndjson      the same, one ref per line, then a summary line
        --explain         the text report shows every ref: shape, candidates, evidence
        --allow-unpushed  let --apply save links to a head commit no remote has
        --refresh         (cops) rebuild indexes that are already cached; (jira) read
                          acli's project list again, and a repo's merged PRs (--for)
        --for OWNER[/REPO]  (jira) whose PRs mean these projects
        --remove          (jira) forget them, or the whole site, and do not learn them again
        --timeout SECONDS give up after this long (exit 2) and stop what is running; default:
                          no limit. Nothing is applied, except that an edit already on its
                          way to GitHub may land. Snapshots and indexes finished by then
                          are kept, so a rerun gets further.
        -n N              (log) how many entries; default 20
        -h, --help        this help

      Base and head: a line unchanged since the base is linked at the base sha
      (stable); new or changed code at the head sha, in the head repo (the fork).

      Cops: a cop (`Style/StringLiterals`) defined in the repo links to its source.
      One from a gem links to its docs at the version Gemfile.lock pins (the latest
      release without a lockfile), or to its source at that release's tag when it has
      no docs page. Each gem version is indexed once and shared by every repo that
      uses it; `pr_links cops` indexes ahead of time the gems named, or those of the
      repos (directories) named, or of the current one.

      JIRA: PROJ-123 links when PROJ is a project this repo is known to use, since UTF-8
      looks like a ticket too. That comes from ticket URLs in the PR itself (remembered
      on --apply) and in the repo's merged PRs (read once, the first time a PR has a key
      it does not know; `pr_links jira --refresh --for OWNER/REPO` reads them again).
      Once a site is known, acli, if logged in to it, lists the site's other projects
      and checks that tickets exist. `pr_links jira acme.atlassian.net PROJ --for acme`
      says so by hand, for a repo or for all of an owner's; without projects, acli lists
      them. `pr_links jira` shows what is known. A project on two sites is ambiguous.

      Auto: in Claude Code, a hook runs this after `gh pr create` and after a
      `gh pr edit` that sets the body. `on` links the PR, `report` (the default) only
      tells Claude what could be linked, `off` does nothing. It gives up on a PR after
      5 minutes. Set it for everything,
      or for one owner or repo, which then wins. `pr_links auto` shows the settings.

      Log: each run, hook decision and cop index build is logged, without the body, to
      ~/.local/state/pr_links/log.jsonl, kept under about 2 MB. A run shows its
      seconds by step, slowest first; `other` is pr_links itself. An index build is
      logged when it starts (building) and when it ends (built or failed).

      Output: the body, with links applied, on stdout (nothing with --apply); the
      report on stderr. With --json/--ndjson, the refs on stdout instead.

      Each ref's status: linked, ambiguous (several candidates, or a plain word),
      unresolved (external: a dependency, core or stdlib; not_found; tool_missing;
      warming; fetch_failed), left_alone (with why), existing_ok, existing_wrong (a
      fix when it is sure), existing_stale (sha not in the clone), existing_unpinned
      (a branch link).

      Exit codes:
        0  every ref linked, verified or left alone on purpose
        1  refs to review (ambiguous, unresolved, wrong/stale/unpinned links), links
           to a commit no remote has, or a cop index that could not be built
        2  usage or operational error (bad flag, not a git checkout, body not UTF-8)

      Examples:
        pr_links widget#42
        pr_links https://github.com/acme/widget/pull/42 --apply
        gh pr create --fill | pr_links --apply
        pr_links acme/widget#42 --ndjson
        pr_links --body pr.md --base origin/release --json
        pr_links -C ~/code/widget --body pr.md --base HEAD~1 --explain
        pr_links widget#42 --apply --timeout 60
        pr_links cops rubocop-rails@2.23.0 rubocop
        pr_links cops ~/code/widget ~/code/gadget
        pr_links auto on acme
        pr_links jira acme.atlassian.net PROJ OPS --for acme/widget
        pr_links jira --refresh --for acme/widget
        pr_links log -n 50 --json

      Learned, in ~/.local/state/pr_links: checkouts.json (where repos are), from each run
      on a PR, and jira.json. Both are safe to edit or delete.

      Env: PR_LINKS_TREKR, PR_LINKS_RQ, PR_LINKS_ACLI (the binaries), PR_LINKS_CACHE (cop indexes,
      and snapshots of commits no worktree has checked out, the last 6 per repo for 2
      days; default ~/.cache/pr_links), PR_LINKS_DEBUG=1 (a trace on an internal error),
      XDG_CONFIG_HOME, XDG_STATE_HOME.
    HELP

    COMMANDS = %w[cops auto jira log hook].freeze

    def parse(argv)
      opts = {}
      parser = OptionParser.new do |o|
        o.on("--repo REPO") { |v| opts[:repo] = v }
        o.on("--pr-json FILE") { |v| opts[:pr_json] = v }
        o.on("--body FILE") { |v| opts[:body] = v }
        o.on("--base REV") { |v| opts[:base] = v }
        o.on("--head REV") { |v| opts[:head] = v }
        o.on("-C DIR") { |v| opts[:dir] = File.expand_path(v) }
        o.on("--apply") { opts[:apply] = true }
        o.on("--allow-unpushed") { opts[:allow_unpushed] = true }
        o.on("--refresh") { opts[:refresh] = true }
        o.on("--timeout SECONDS", Float) { |v| opts[:timeout] = v }
        o.on("--remove") { opts[:remove] = true }
        o.on("--for SCOPE") { |v| opts[:for] = v }
        o.on("-n N", Integer) { |v| opts[:count] = v }
        o.on("-j", "--json") { opts[:format] = :json }
        o.on("-J", "--ndjson") { opts[:format] = :ndjson }
        o.on("--explain") { opts[:explain] = true }
        o.on("-h", "--help") { opts[:help] = true }
      end
      args = parser.parse(argv)
      if opts[:timeout]
        raise UsageError, "--timeout takes a number of seconds above 0" unless opts[:timeout].positive?
        raise UsageError, "--timeout does not go with `pr_links #{args.first}`" if (COMMANDS - ["cops"]).include?(args.first)
      end
      raise UsageError, "--for and --remove go with `pr_links jira`" if (opts[:for] || opts[:remove]) && args.first != "jira"
      raise UsageError, "--refresh goes with `pr_links cops` or `jira`" if opts[:refresh] && !%w[cops jira].include?(args.first)
      if COMMANDS.include?(args.first)
        opts[args.first.to_sym] = args.drop(1)
        return opts
      end
      raise UsageError, "-n goes with `pr_links log`" if opts[:count]
      raise UsageError, "one PR at a time: #{args.join(" ")}" if args.size > 1

      if args.first == "-"
        opts[:stdin] = true
      elsif args.any?
        opts[:pr] = pr_ref(args.first) or raise UsageError, "#{args.first} is not a PR (a URL, OWNER/REPO#N, REPO#N or N); see --help"
      end
      opts
    end

    PR_REF = %r{\A(?:(?:https?://)?(?:www\.)?github\.com/(?<url_repo>[\w.-]+/[\w.-]+)/pull/(?<url_n>\d+)(?:[/?#]\S*)?
                  |(?<repo>(?:[\w.-]+/)?[\w.-]+)?\#(?<n>\d+)
                  |(?<bare>\d+))\z}x.freeze

    # [repo as written (OWNER/NAME, NAME or nil), number], or nil when `s` names no PR.
    def pr_ref(s)
      m = s.strip.match(PR_REF) or return
      [m[:url_repo] || m[:repo], (m[:url_n] || m[:n] || m[:bare]).to_i]
    end

    def gh(*args, stdin: "")
      command = "gh #{args.first(2).join(" ")}"
      out, err, st = Steps.time(command) { Steps.capture({}, "gh", *args, stdin_data: stdin) }
      raise UsageError, "#{command}: #{err.strip}" unless st.success?

      out.force_encoding(Encoding::UTF_8)
    rescue SystemCallError => e
      raise UsageError, "#{command}: #{e.message}"
    end

    def gh_pr(repo, number, fields)
      JSON.parse(gh("pr", "view", number.to_s, "-R", repo, "--json", fields))
    end

    # {remote name => OWNER/NAME} of the checkout's GitHub remotes.
    def github_remotes(git)
      return {} unless git

      git.run("remote").to_s.split("\n").map { |r| [r, remote_repo(git, r)] }.select(&:last).to_h
    end

    # The PR's repo, OWNER/NAME: as written, or the remote of that name. A fork's PRs
    # live in the repo it was forked from, which `upstream` names by convention.
    # nil when the checkout is of some other repo, unless -C vouches for it.
    def pr_repo(named, remotes, trusted)
      known = [remotes["upstream"], remotes["origin"], *remotes.values].compact
      return known.first unless named
      return known.find { |r| r.split("/").last.casecmp?(named) } unless named.include?("/")

      named if trusted || known.any? { |r| r.casecmp?(named) }
    end

    def elsewhere(named, dir, remotes)
      here = remotes.any? ? "#{dir} is a checkout of #{remotes["origin"] || remotes.values.first}" : "#{dir} is not a checkout of a GitHub repo"
      "run this from a checkout of #{named || "the PR's repo"}, or point to one with `-C DIR`, once (#{here})"
    end

    # The commit, fetched from the PR's repo when the clone lacks it. Leaves the
    # user's refs and FETCH_HEAD alone.
    def pr_commit(git, remotes, repo, sha, refspec)
      git.rev(sha) || begin
        remote = remotes.key(remotes.values.find { |r| r.casecmp?(repo) }) || "origin"
        git.run("fetch", "-q", "--no-write-fetch-head", remote, refspec)
        git.rev(sha)
      end or raise UsageError, "commit #{sha.to_s[0, 7]} is not in #{git.dir}, and fetching #{refspec} did not bring it"
    end

    def remote_repo(git, remote)
      url = git.run("remote", "get-url", remote)&.strip or return
      url[%r{github\.com[:/]([^/]+/[^/]+?)(?:\.git)?/?\z}, 1]
    end

    # The repo of a remote branch holding the head commit: the branch's upstream
    # when it holds it, else the only remote that does, else origin.
    def head_remote_repo(git, head)
      remotes = git.run("branch", "-r", "--contains", head).to_s.lines
                   .map { |l| l.strip.split("/").first }.reject { |r| r.include?("->") }.uniq
      upstream = git.run("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}")&.strip&.split("/")&.first
      pick = remotes.include?(upstream) ? upstream : (remotes.size == 1 ? remotes.first : ("origin" if remotes.include?("origin")))
      pick && remote_repo(git, pick)
    end

    def read_body(source, stdin)
      raw = source == "-" ? stdin.read : File.binread(source)
      body = raw.dup.force_encoding(Encoding::UTF_8)
      unless body.valid_encoding?
        at = 0
        body.each_char do |ch|
          break unless ch.valid_encoding?

          at += ch.bytesize
        end
        raise UsageError, "#{source == "-" ? "stdin" : source} is not valid UTF-8 (first bad byte at offset #{at}); save it as UTF-8"
      end
      body
    rescue SystemCallError => e
      raise UsageError, e.message
    end

    def shallow_hint(git)
      git.shallow? ? " This is a shallow clone: `git fetch --deepen=200` (or `git fetch --unshallow`) and retry." : ""
    end

    REREAD = 20 # seconds: a run that took longer may have missed an edit to the description

    # `note` collects what the log says about the run. `report`, if given, is called with the
    # refs and warnings in place of the text report.
    def main(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr, via: "cli", note: {}, report: nil)
      Steps.start
      code = run(argv, note, stdin: stdin, stdout: stdout, stderr: stderr, report: report)
    rescue UsageError, OptionParser::ParseError, JSON::ParserError => e
      note["error"] = e.message
      stderr.puts "pr_links: #{e.message}"
      code = 2
    rescue StandardError => e
      raise if ENV["PR_LINKS_DEBUG"]

      note.update("error" => "#{e.class}: #{e.message}", "trace" => Array(e.backtrace).first(5))
      stderr.puts "pr_links: internal error: #{e.class}: #{e.message} (`pr_links log --json` has the trace)"
      code = 2
    ensure
      if !note["unlogged"] || note["trace"]
        Log.write("run", { "via" => via, "args" => argv, "exit" => code, "seconds" => Steps.elapsed, "steps" => Steps.spent }.merge(note))
      end
    end

    def auto(args, opts, stdout)
      mode, scope, *extra = args
      if mode
        raise UsageError, "usage: pr_links auto [on|report|off [OWNER[/REPO]]]" if !Settings::MODES.include?(mode) || extra.any? || (scope && !scope.match?(Settings::SCOPE))

        Settings.set(mode, scope)
      end
      conf = { "auto" => "report", "scopes" => {} }.merge(Settings.load)
      return stdout.puts(JSON.generate(conf)) if opts[:format]

      stdout.puts "auto: #{conf["auto"]}"
      conf["scopes"].sort.each { |k, v| stdout.puts "  #{k}: #{v}" }
    end

    def jira(args, opts, stdout, stderr)
      site, *projects = args
      if opts[:refresh]
        raise UsageError, "usage: pr_links jira --refresh [--for OWNER/REPO]" if site || opts[:remove] || (opts[:for] && !opts[:for].match?(Settings::SCOPE))

        jira = Jira.new(opts[:for].to_s, "", acli: ENV.fetch("PR_LINKS_ACLI", "acli"), scan: opts[:for].to_s.include?("/"))
        jira.refresh.each { |w| stderr.puts "pr_links: #{w}" }
      elsif site || opts[:for] || opts[:remove]
        base = site.to_s[%r{\A(?:https://)?([\w-]+(?:\.[\w-]+)+(?:/[\w.-]+)*?)(?:/browse)?/?\z}, 1]
        raise UsageError, "usage: pr_links jira [SITE [PROJECT]... --for OWNER[/REPO] [--remove]]" unless base && opts[:for]&.match?(Settings::SCOPE)

        bad = projects.reject { |p| p.match?(/\A[A-Z][A-Z0-9_]+\z/) }
        raise UsageError, "not a project key: #{bad.join(" ")}" if bad.any?

        Jira.public_send(opts[:remove] ? :forget : :add, opts[:for], "https://#{base}", projects)
      end
      state = Jira.load
      return stdout.puts(JSON.generate(state)) if opts[:format]

      stdout.puts "no JIRA projects known yet" if state["known"].empty?
      state["known"].sort.each do |scope, sites|
        sites.sort.each { |s, keys| stdout.puts "#{scope}: #{s} #{keys.join(" ")}#{" (+#{state["acli"][s]["projects"].size} listed by acli)" if state["acli"][s]}".rstrip }
      end
    end

    def log(opts, stdout)
      rows = Log.tail(opts[:count] || 20)
      case opts[:format]
      when :json then stdout.puts JSON.generate(rows)
      when :ndjson then rows.each { |r| stdout.puts JSON.generate(r) }
      else rows.each { |r| stdout.puts log_line(r) }
      end
    end

    def log_line(r)
      what = r["pr"] || r["repo"] || (r["gem"] && [r["gem"], r["revision"]&.slice(0, 7) || r["version"]].compact.join(" ")) || Array(r["args"]).join(" ")
      counts = r["counts"] && "#{r["counts"]["linked"]} linked, #{Array(r["review"]).size} to review"
      steps = r["steps"]&.map { |k, v| "#{k} #{v}" }&.join(", ")
      state = r["state"] && "#{"re" if r["refresh"] && r["state"] != "failed"}#{r["state"]}"
      learned = r["learned"]&.map { |site, keys| ["#{site}:", *keys].join(" ") }&.join(", ")
      facts = [("learned #{learned}" if learned), ("applied" if r["applied"]), ("in #{r["checkout"]}" if r["checkout"]), counts, state, ("#{r["cops"]} cops" if r["cops"]), ("#{r["with_docs"]} with docs" if r["with_docs"]), r["skipped"]&.prepend("skipped: "),
               r["error"]&.prepend("error: "), ("#{r["seconds"]}s#{" (#{steps})" unless steps.to_s.empty?}" if r["seconds"])].compact.join(", ")
      "#{Time.parse(r["at"]).localtime.strftime("%Y-%m-%d %H:%M:%S %Z")}  #{(r["via"] || r["event"]).ljust(5)}  #{what}#{": " unless what.empty?}#{facts}"
    end

    def run(argv, note, stdin:, stdout:, stderr:, report:)
      opts = parse(argv)
      if opts[:help]
        note["unlogged"] = true
        stdout.write(HELP)
        return 0
      end
      Steps.limit(opts[:timeout])
      note["unlogged"] = true if %i[log auto jira hook].any? { |c| opts[c] } # the hook logs the runs it makes
      Hook.run(stdin, stdout) if opts[:hook]
      auto(opts[:auto], opts, stdout) if opts[:auto]
      jira(opts[:jira], opts, stdout, stderr) if opts[:jira]
      log(opts, stdout) if opts[:log]
      return 0 if note["unlogged"]

      cache = ENV.fetch("PR_LINKS_CACHE", File.expand_path("~/.cache/pr_links"))
      return CopsCommand.run(opts, cache, stdout, stderr) if opts[:cops]

      opts[:stdin] = true if %i[pr pr_json body].none? { |k| opts[k] } && !stdin.tty?
      sources = %i[pr pr_json body stdin].count { |k| opts[k] }
      if sources != 1
        stderr.write(HELP) if sources.zero?
        raise UsageError, "usage: pr_links [SOURCE] [options]: give exactly one of a PR, --body, --pr-json (see --help)"
      end
      if opts[:stdin]
        text = read_body("-", stdin)
        opts[:pr] = pr_ref(text)
        opts[:body] = "-" unless opts[:pr]
      end
      raise UsageError, "--apply takes a PR or --body FILE" if opts[:apply] && (opts[:pr_json] || opts[:body] == "-")
      raise UsageError, "--json and --ndjson only report; drop --apply" if opts[:apply] && opts[:format]
      raise UsageError, "--base and --head go with --body" if (opts[:base] || opts[:head]) && !opts[:body]

      dir = opts[:dir] || Dir.pwd
      raise UsageError, "no directory #{dir}" unless File.directory?(dir)

      top = Git.new(dir).toplevel
      raise UsageError, "#{dir} is not in a git checkout" unless top || opts[:pr]

      git = Git.new(top) if top
      remotes = github_remotes(git)
      if opts[:pr]
        named, number = opts[:pr]
        named ||= opts[:repo]
        rq = Rq.new(ENV.fetch("PR_LINKS_RQ", "rq"))
        checkouts = Checkouts.new(rq)
        base_repo = pr_repo(named, remotes, top && opts[:dir])
        if base_repo.nil? && named && !opts[:dir] && (found = checkouts.find(named))
          base_repo, git, remotes = found
          note["checkout"] = git.dir
          stderr.puts "reading the code in #{git.dir}"
        end
        unless base_repo
          note["outside"] = true
          raise UsageError, elsewhere(named, dir, remotes)
        end
        checkouts.remember(base_repo, git) if remotes.values.any? { |r| r.casecmp?(base_repo) }
        note["pr"] = "https://github.com/#{base_repo}/pull/#{number}"
        meta = gh_pr(base_repo, number, "body,baseRefName,headRefName,headRepository,headRepositoryOwner,baseRefOid,headRefOid")
      else
        base_repo = opts[:repo] || remotes["origin"]
        raise UsageError, "no --repo, and origin is not a GitHub remote" unless base_repo
      end

      warnings = []
      if opts[:body]
        body = text || read_body(opts[:body], stdin)
        head_from = opts[:head] || "HEAD"
        head = git.rev(head_from) or raise UsageError, "no commit #{head_from}.#{shallow_hint(git)}"
        base_ref = opts[:base] || git.run("symbolic-ref", "--short", "refs/remotes/origin/HEAD")&.strip || "main"
        base_tip = git.rev(base_ref) or raise UsageError, "no commit #{base_ref}; pass --base.#{shallow_hint(git)}"
        head_repo = head_remote_repo(git, head) || base_repo
        base_from = "merge-base of #{base_ref} and #{head_from}"
      else
        meta ||= JSON.parse(read_body(opts[:pr_json], stdin))
        body = meta["body"].to_s
        head, base_tip = meta.values_at("headRefOid", "baseRefOid")
        if opts[:pr]
          head = pr_commit(git, remotes, base_repo, head, "refs/pull/#{number}/head")
          base_tip = pr_commit(git, remotes, base_repo, base_tip, base_tip)
        else
          head = git.rev(head) or raise UsageError, "head #{meta["headRefOid"].to_s[0, 7]} is not in #{git.dir}; fetch the PR branch first"
          base_tip = git.rev(base_tip) or raise UsageError, "base #{meta["baseRefOid"].to_s[0, 7]} is not in #{git.dir}; fetch first"
        end
        head_repo = meta.dig("headRepository", "nameWithOwner").to_s
        head_repo = [meta.dig("headRepositoryOwner", "login"), meta.dig("headRepository", "name")].compact.join("/") if head_repo.empty?
        head_repo = base_repo unless head_repo.include?("/")
        head_from = "the PR's head"
        base_from = "merge-base of the PR's base and head"
      end
      base = git.run("merge-base", base_tip, head)&.strip or
        raise UsageError, "no merge-base of #{base_tip[0, 7]} and #{head[0, 7]}.#{shallow_hint(git)}"
      warnings << "shallow clone: the merge-base may be wrong; `git fetch --deepen=200` (or `--unshallow`) to be sure" if git.shallow?
      warnings << "base and head are the same commit (#{git.short(head)}): nothing to compare; pass --base" if base == head

      bom = body.start_with?("﻿") ? "﻿" : ""
      body = body.delete_prefix(bom)
      linker = Linker.new(
        git: git, base_repo: base_repo, head_repo: head_repo, base: base, head: head,
        trekr: Trekr.new(ENV.fetch("PR_LINKS_TREKR", "trekr")),
        rq: rq || Rq.new(ENV.fetch("PR_LINKS_RQ", "rq")),
        cache: cache, cops: Cops::Store.new(File.join(cache, "cops")),
        jira: Jira.new(base_repo, body, acli: ENV.fetch("PR_LINKS_ACLI", "acli"), scan: !opts[:pr].nil?)
      )
      begin
        refs = linker.analyze(body)
      ensure
        Linker.prune(cache) # a run that timed out leaves snapshots too
      end
      out = bom + linker.rewrite(body, refs)
      # Someone else's PR may name any site; one being applied to is the user's.
      Jira.learn(base_repo, Jira.urls(body)) if opts[:apply]

      # A PR's shas come from GitHub, so they are pushed by definition.
      pushed = ->(s) { !opts[:body] || git.pushed?(s) }
      sides = {
        "base" => { "sha" => base, "short" => git.short(base), "repo" => base_repo, "from" => base_from, "pushed" => pushed.call(base) },
        "head" => { "sha" => head, "short" => git.short(head), "repo" => head_repo, "from" => head_from, "pushed" => pushed.call(head) }
      }
      missing = linker.tools_missing
      warnings.concat(missing.map { |t| "#{t} not found: refs that need it are unresolved (PR_LINKS_TREKR, PR_LINKS_RQ name the binaries)" })
      code = refs.any? { |r| REVIEW.include?(r.status) } || sides.values.any? { |s| !s["pushed"] } ? 1 : 0
      note["counts"] = refs.group_by(&:status).map { |s, rs| [s, rs.size] }.to_h.tap { |h| h["linked"] ||= 0 }
      note["review"] = refs.select { |r| REVIEW.include?(r.status) }.map { |r| [r.query, r.status, r.reason] }.uniq.first(50)
      note["warnings"] = warnings if warnings.any?
      summary = Report.summary(refs, missing, warnings, code)

      case opts[:format]
      when :json
        stdout.puts JSON.pretty_generate(sides.merge("head_pushed" => sides["head"]["pushed"], "refs" => refs.map(&:as_json), "summary" => summary))
      when :ndjson
        refs.each { |r| stdout.puts JSON.generate(r.as_json) }
        stdout.puts JSON.generate(sides.merge("head_pushed" => sides["head"]["pushed"], "summary" => summary))
      else
        stdout.write(out) unless opts[:apply]
        report ? report.call(refs, warnings) : Report.text(stderr, refs, sides, warnings, explain: opts[:explain])
        return code unless opts[:apply] && out != bom + body

        if !sides["head"]["pushed"] && !opts[:allow_unpushed]
          note["skipped"] = "head is on no remote"
          stderr.puts "not applied: head #{sides["head"]["short"]} is on no remote (push it, or --allow-unpushed)"
        elsif opts[:pr]
          if Steps.elapsed > REREAD && gh_pr(base_repo, number, "body")["body"] != meta["body"]
            raise UsageError, "the description of #{note["pr"]} changed while this ran, so nothing was applied; run it again"
          end

          gh("pr", "edit", number.to_s, "-R", base_repo, "--body-file", "-", stdin: out)
          note["applied"] = true
          stderr.puts "applied to #{note["pr"]}"
        else
          File.write(opts[:body], out)
          note["applied"] = true
          stderr.puts "applied to #{opts[:body]}"
        end
      end
      code
    end
  end
end
