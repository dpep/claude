# frozen_string_literal: true

module PrLinks
  # Where each repo was last found, so that a PR can be linked from any directory. Only
  # a hint: a directory counts once its remotes say that it still holds the repo.
  class Checkouts
    STATE = "checkouts.json"

    def initialize(rq)
      @rq = rq
    end

    # [OWNER/NAME, its checkout's Git, its remotes] for a repo as written in a PR, or nil.
    def find(named)
      known = load
      gone = known.reject { |repo, dir| !same_name?(repo, named) || holds(dir, repo) }
      save(known.reject { |repo, _| gone.key?(repo) }) if gone.any?
      found = ((known.to_a - gone.to_a) + @rq.checkouts).select { |repo, _| same_name?(repo, named) }.uniq(&:last).map { |_, dir| holds(dir, named) }.compact
      repos = found.map { |repo, *| repo.downcase }.uniq
      raise UsageError, "#{named} could be #{repos.sort.join(" or ")}: name the owner" if repos.size > 1

      found.first
    end

    # The main worktree, since linked ones come and go. One that is still there is kept:
    # any clone will do, and a throwaway must not displace it.
    def remember(repo, git)
      known = load
      return if File.directory?(known[repo.downcase].to_s)

      save(known.merge(repo.downcase => git.worktrees.keys.first || git.dir))
    end

    private

    # A fork goes by another owner, so the name finds it and the remotes decide.
    def same_name?(repo, named)
      repo.split("/").last.casecmp?(named.split("/").last)
    end

    def holds(dir, named)
      top = File.directory?(dir) && Git.new(dir).toplevel or return
      git = Git.new(top)
      remotes = CLI.github_remotes(git)
      repo = CLI.pr_repo(named, remotes, false)
      repo && [repo, git, remotes]
    end

    def load
      State.load(STATE).select { |_, dir| dir.is_a?(String) }
    end

    def save(known)
      State.save(STATE, known.sort.to_h)
    end
  end
end
