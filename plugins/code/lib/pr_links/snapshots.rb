# frozen_string_literal: true

module PrLinks
  # Directories holding a repo at a commit. Whole checkouts, one per sha, and quick to make
  # again, so few are kept.
  class Snapshots
    DAYS = 2
    KEPT = 6 # per repo: a few PRs' base and head
    IN_USE = 3600 # seconds: longer than a run takes, which touches its snapshots as it starts on them

    # `root` is the repo's own directory in the cache; the block readies each directory once.
    def initialize(git, root, &prepare)
      @git = git
      @root = root
      @prepare = prepare
      @dirs = {}
      @borrowed = {}
    end

    # Exactly that commit, for tools that read files on disk: a worktree of the repo that is
    # already there, else a shared clone.
    def at(sha)
      @dirs[sha] ||= begin
        dir = worktree_at(sha) || begin
          own = File.join(@root, sha)
          unless File.directory?(File.join(own, ".git"))
            FileUtils.mkdir_p(@root)
            Steps.time("snapshot") { checkout(sha, own) }
          end
          FileUtils.touch(own) # prune keeps what is in use
          own
        end
        # Resolved (/var -> /private/var), as trekr and rq report roots.
        File.realpath(dir).tap { |real| @prepare.call(real) }
      end
    end

    # Whether every worktree lent out is still as it was.
    def intact?
      @borrowed.all? { |dir, sha| pristine?(dir, sha) }
    end

    # Starts over with clones of its own, which nobody edits.
    def own_only!
      @own_only = true
      [@dirs, @borrowed].each(&:clear)
    end

    # `cache` holds every repo's, beside the cop indexes, which are small and stay.
    def self.prune(cache)
      Dir.glob(File.join(cache, "*__*")).each do |repo|
        dirs = last_used(File.join(repo, "*"))
        old = dirs.select { |_, used| Time.now - used > DAYS * 86_400 }
        idle = dirs.select { |_, used| Time.now - used > IN_USE }
        ((dirs.drop(KEPT) & idle) | old).each { |dir, _| FileUtils.rm_rf(dir) }
      end
    end

    # [[dir, time], ...], latest first.
    def self.last_used(glob)
      Dir.glob(glob).map do |dir|
        [dir, File.mtime(dir)]
      rescue Errno::ENOENT
        nil # another run pruned it
      end.compact.sort_by(&:last).reverse
    end

    private

    def worktree_at(sha)
      return if @own_only

      @worktrees ||= @git.worktrees
      dir = @worktrees.select { |_, at| at == sha }.keys.find { |d| pristine?(d, sha) }
      @borrowed[dir] = sha if dir
      dir
    end

    # Nothing edited, untracked or left out, and no submodule's files for the tools to index.
    def pristine?(dir, sha)
      git = Git.new(dir)
      git.rev("HEAD") == sha &&
        git.run("status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=all") == "" &&
        git.run("config", "--get", "core.sparseCheckout")&.strip != "true" &&
        @git.tree(sha).none? { |path, type| type == "commit" && File.exist?(File.join(dir, path, ".git")) }
    end

    def checkout(sha, dir)
      tmp = "#{dir}.tmp#{Process.pid}"
      [["clone", "-q", "--shared", "--no-checkout", @git.dir, tmp], ["-C", tmp, "checkout", "-q", "--detach", sha]].each do |args|
        _, err, st = Steps.capture({}, "git", *args)
        raise UsageError, "cannot check out #{sha[0, 7]}: #{err.strip}" unless st.success?
      end
      File.rename(tmp, dir)
    rescue Errno::ENOTEMPTY, Errno::EEXIST
      nil # another run made it first
    ensure
      FileUtils.rm_rf(tmp)
    end
  end
end
