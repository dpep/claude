# frozen_string_literal: true

module PrLinks
  # An inherited GIT_DIR would point every `git -C` at some other repository.
  GIT_ENV = { "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil }.freeze

  class Git
    attr_reader :dir

    def initialize(dir)
      @dir = dir
      @shows = {}
      @trees = {}
      @hunks = {}
    end

    def run(*args)
      out, _err, st = Steps.time(args.first == "fetch" ? "git fetch" : "git") do
        Steps.capture(GIT_ENV, "git", "-c", "core.quotepath=off", "-C", dir, *args)
      end
      st.success? ? out.force_encoding(Encoding::UTF_8).scrub : nil
    end

    # {directory => the commit checked out there}
    def worktrees
      run("worktree", "list", "--porcelain").to_s.split("\n\n").map do |entry|
        [entry[/^worktree (.+)$/, 1], entry[/^HEAD (\h+)$/, 1]]
      end.select { |dir, sha| sha && File.directory?(dir) }.to_h
    end

    def toplevel
      run("rev-parse", "--show-toplevel")&.strip
    end

    def shallow?
      run("rev-parse", "--is-shallow-repository")&.strip == "true"
    end

    def rev(ref)
      run("rev-parse", "--verify", "--quiet", "#{ref}^{commit}")&.strip
    end

    def short(sha)
      run("rev-parse", "--short=7", sha).strip
    end

    def pushed?(sha)
      !run("branch", "-r", "--contains", sha).to_s.strip.empty?
    end

    def lines(sha, path)
      @shows.fetch([sha, path]) do
        out = run("show", "#{sha}:#{path}")
        @shows[[sha, path]] = out&.lines&.map(&:chomp)
      end
    end

    # {path => "blob" | "commit" (a submodule)}
    def tree(sha)
      @trees[sha] ||= run("ls-tree", "-r", "-z", sha).to_s.split("\0").map do |e|
        meta, path = e.split("\t", 2)
        [path, meta.split(" ")[1]]
      end.to_h
    end

    def files(sha)
      tree(sha).keys
    end

    def changed(base, head)
      run("diff", "--no-renames", "--name-status", "-z", base, head).to_s.split("\0").each_slice(2).map do |st, path|
        [path, st[0]]
      end.to_h
    end

    # [[old_start, old_count, new_start, new_count], ...]
    def hunks(base, head, path)
      @hunks[[base, head, path]] ||= run("diff", "--no-renames", "-U0", base, head, "--", path).to_s.lines.map do |l|
        m = l.match(/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/) or next
        [m[1].to_i, (m[2] || 1).to_i, m[3].to_i, (m[4] || 1).to_i]
      end.compact
    end

    # Diff lines touched on each side: {path => {head: [lineno...], base: [lineno...]}}
    def touched_lines(base, head)
      out = run("diff", "--no-renames", "-U0", base, head).to_s
      res = Hash.new { |h, k| h[k] = { head: [], base: [] } }
      path = nil
      old_ln = new_ln = 0
      out.each_line do |l|
        if l.start_with?("+++ ")
          # git marks a path holding a space with a trailing tab.
          path = l[4..].chomp.chomp("\t").sub(%r{\Ab/}, "")
          path = nil if path == "/dev/null"
        elsif l.start_with?("--- ")
          old = l[4..].chomp.chomp("\t").sub(%r{\Aa/}, "")
          path = old unless old == "/dev/null"
        elsif (m = l.match(/^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/))
          old_ln = m[1].to_i
          new_ln = m[2].to_i
        elsif path && l.start_with?("+")
          res[path][:head] << new_ln
          new_ln += 1
        elsif path && l.start_with?("-")
          res[path][:base] << old_ln
          old_ln += 1
        end
      end
      res
    end

    # Head line -> base line when the line is outside every hunk, else nil.
    def base_line(base, head, path, line)
      offset = 0
      hunks(base, head, path).each do |os, oc, ns, nc|
        new_end = nc.zero? ? ns : ns + nc - 1
        return nil if nc.positive? && line.between?(ns, new_end)
        break if line < (nc.zero? ? ns + 1 : ns)

        offset += oc - nc
      end
      line + offset
    end
  end
end
