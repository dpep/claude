# frozen_string_literal: true

module PrLinks
  # What GitHub, through gh, and a checkout's remotes say about PRs and repos.
  module GitHub
    module_function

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

    def pr(repo, number, fields)
      JSON.parse(gh("pr", "view", number.to_s, "-R", repo, "--json", fields))
    end

    # {remote name => OWNER/NAME} of the checkout's GitHub remotes.
    def remotes(git)
      return {} unless git

      git.run("remote").to_s.split("\n").map { |r| [r, remote_repo(git, r)] }.select(&:last).to_h
    end

    def remote_repo(git, remote)
      url = git.run("remote", "get-url", remote)&.strip or return
      url[%r{github\.com[:/]([^/]+/[^/]+?)(?:\.git)?/?\z}, 1]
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

    # The repo of a remote branch holding the head commit: the branch's upstream
    # when it holds it, else the only remote that does, else origin.
    def head_repo(git, head)
      remotes = git.run("branch", "-r", "--contains", head).to_s.lines
                   .map { |l| l.strip.split("/").first }.reject { |r| r.include?("->") }.uniq
      upstream = git.run("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}")&.strip&.split("/")&.first
      pick = remotes.include?(upstream) ? upstream : (remotes.size == 1 ? remotes.first : ("origin" if remotes.include?("origin")))
      pick && remote_repo(git, pick)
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
  end
end
