# frozen_string_literal: true

module PrLinks
  # What to link: a body, from a PR, a saved PR or a draft, and the commits its links go to.
  class Target
    REREAD = 20 # seconds: a run that took longer may have missed an edit to the description

    attr_reader :git, :base_repo, :head_repo, :base, :head, :body, :bom, :warnings

    # `opts` names one source, as `pr`, `pr_json` or `body`; `text` is a body already read.
    def initialize(opts, note, rq:, text:, stdin:, stderr:)
      @opts = opts
      @note = note
      @warnings = []
      find_repo(rq, stderr)
      opts[:body] ? read_draft(text, stdin) : read_pr(stdin)
      base_tip = @base
      @base = git.run("merge-base", base_tip, head)&.strip or
        raise UsageError, "no merge-base of #{base_tip[0, 7]} and #{head[0, 7]}.#{shallow_hint}"
      warnings << "shallow clone: the merge-base may be wrong; `git fetch --deepen=200` (or `--unshallow`) to be sure" if git.shallow?
      warnings << "base and head are the same commit (#{git.short(head)}): nothing to compare; pass --base" if base == head
      @bom = body.start_with?("\uFEFF") ? "\uFEFF" : ""
      @body = body.delete_prefix(bom)
    end

    def self.read(source, stdin)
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

    def sides
      @sides ||= {
        "base" => { "sha" => base, "short" => git.short(base), "repo" => base_repo, "from" => @base_from, "pushed" => pushed?(base) },
        "head" => { "sha" => head, "short" => git.short(head), "repo" => head_repo, "from" => @head_from, "pushed" => pushed?(head) }
      }
    end

    # Puts `out` where the body came from, and returns the name of that.
    def save(out)
      if @opts[:pr]
        if Steps.elapsed > REREAD && GitHub.pr(base_repo, @number, "body")["body"] != @meta["body"]
          raise UsageError, "the description of #{@note["pr"]} changed while this ran, so nothing was applied; run it again"
        end

        GitHub.gh("pr", "edit", @number.to_s, "-R", base_repo, "--body-file", "-", stdin: out)
        @note["pr"]
      else
        File.write(@opts[:body], out)
        @opts[:body]
      end
    end

    private

    def find_repo(rq, stderr)
      dir = @opts[:dir] || Dir.pwd
      raise UsageError, "no directory #{dir}" unless File.directory?(dir)

      top = Git.new(dir).toplevel
      raise UsageError, "#{dir} is not in a git checkout" unless top || @opts[:pr]

      @git = Git.new(top) if top
      @remotes = GitHub.remotes(git)
      return find_pr(dir, top, rq, stderr) if @opts[:pr]

      @base_repo = @opts[:repo] || @remotes["origin"]
      raise UsageError, "no --repo, and origin is not a GitHub remote" unless base_repo
    end

    def find_pr(dir, top, rq, stderr)
      named, @number = @opts[:pr]
      named ||= @opts[:repo]
      checkouts = Checkouts.new(rq)
      @base_repo = GitHub.pr_repo(named, @remotes, top && @opts[:dir])
      if base_repo.nil? && named && !@opts[:dir] && (found = checkouts.find(named))
        @base_repo, @git, @remotes = found
        @note["checkout"] = git.dir
        stderr.puts "reading the code in #{git.dir}"
      end
      unless base_repo
        @note["outside"] = true
        raise UsageError, elsewhere(named, dir)
      end
      checkouts.remember(base_repo, git) if @remotes.values.any? { |r| r.casecmp?(base_repo) }
      @note["pr"] = "https://github.com/#{base_repo}/pull/#{@number}"
      @meta = GitHub.pr(base_repo, @number, "body,baseRefName,headRefName,headRepository,headRepositoryOwner,baseRefOid,headRefOid")
    end

    def elsewhere(named, dir)
      here = @remotes.any? ? "#{dir} is a checkout of #{@remotes["origin"] || @remotes.values.first}" : "#{dir} is not a checkout of a GitHub repo"
      "run this from a checkout of #{named || "the PR's repo"}, or point to one with `-C DIR`, once (#{here})"
    end

    def read_draft(text, stdin)
      @body = text || Target.read(@opts[:body], stdin)
      @head_from = @opts[:head] || "HEAD"
      @head = git.rev(@head_from) or raise UsageError, "no commit #{@head_from}.#{shallow_hint}"
      base_ref = @opts[:base] || git.run("symbolic-ref", "--short", "refs/remotes/origin/HEAD")&.strip || "main"
      @base = git.rev(base_ref) or raise UsageError, "no commit #{base_ref}; pass --base.#{shallow_hint}"
      @head_repo = GitHub.head_repo(git, head) || base_repo
      @base_from = "merge-base of #{base_ref} and #{@head_from}"
    end

    def read_pr(stdin)
      @meta ||= JSON.parse(Target.read(@opts[:pr_json], stdin))
      @body = @meta["body"].to_s
      head, base = @meta.values_at("headRefOid", "baseRefOid")
      if @opts[:pr]
        @head = GitHub.pr_commit(git, @remotes, base_repo, head, "refs/pull/#{@number}/head")
        @base = GitHub.pr_commit(git, @remotes, base_repo, base, base)
      else
        @head = git.rev(head) or raise UsageError, "head #{head.to_s[0, 7]} is not in #{git.dir}; fetch the PR branch first"
        @base = git.rev(base) or raise UsageError, "base #{base.to_s[0, 7]} is not in #{git.dir}; fetch first"
      end
      @head_repo = @meta.dig("headRepository", "nameWithOwner").to_s
      @head_repo = [@meta.dig("headRepositoryOwner", "login"), @meta.dig("headRepository", "name")].compact.join("/") if @head_repo.empty?
      @head_repo = base_repo unless @head_repo.include?("/")
      @head_from = "the PR's head"
      @base_from = "merge-base of the PR's base and head"
    end

    # A PR's shas come from GitHub, so they are pushed by definition.
    def pushed?(sha)
      !@opts[:body] || git.pushed?(sha)
    end

    def shallow_hint
      git.shallow? ? " This is a shallow clone: `git fetch --deepen=200` (or `git fetch --unshallow`) and retry." : ""
    end
  end
end
