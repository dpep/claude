# frozen_string_literal: true

module PrLinks
  CODE_EXT = %w[rb rbi rake erb haml slim gemspec rs go py ts tsx js jsx mjs c h cc cpp java kt swift
                sh bash zsh yml yaml json toml md sql proto graphql gql lock txt].freeze
  IDENT = /[A-Za-z_][A-Za-z0-9_]*[?!=]?/.freeze
  # A leading underscore is Python's private-class convention (`_LiveGlobals`).
  CONST = /\A(?:::)?_*[A-Z]\w*(?:::_*[A-Z]\w*)*\z/.freeze
  QUALIFIED = /\A((?:::)?[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)(#|\.|::)(#{IDENT})\z/.freeze

  class Linker
    def initialize(git:, base_repo:, head_repo:, base:, head:, trekr:, rq:, cache:, cops:, jira:)
      @git = git
      @base_repo = base_repo
      @head_repo = head_repo
      @base = base
      @head = head
      @trekr = trekr
      @rq = rq
      @cache = cache
      @cops = cops
      @jira = jira
      @changed = git.changed(base, head)
      @memo = {}
      @snapshots = {}
      @borrowed = {}
    end

    def sha(side)
      side == :head ? @head : @base
    end

    def repo(side)
      side == :head ? @head_repo : @base_repo
    end

    def short(side)
      @git.short(sha(side))
    end

    # Tools this repo's refs need that are not on PATH.
    def tools_missing
      [(@trekr if ruby_repo?), (@rq if other_code?)].compact.reject(&:ok?).map(&:name)
    end

    def snapshot(side)
      snapshot_at(sha(side))
    end

    SNAPSHOT_DAYS = 2
    SNAPSHOTS = 6 # per repo: a few PRs' base and head
    IN_USE = 3600 # seconds: longer than a run takes, which touches its snapshots as it starts on them

    # Snapshots are whole checkouts, one per sha, and quick to make again, so few are
    # kept. Cop indexes are small and stay.
    def self.prune(cache)
      Dir.glob(File.join(cache, "*__*")).each do |repo|
        dirs = last_used(File.join(repo, "*"))
        old = dirs.select { |_, used| Time.now - used > SNAPSHOT_DAYS * 86_400 }
        idle = dirs.select { |_, used| Time.now - used > IN_USE }
        ((dirs.drop(SNAPSHOTS) & idle) | old).each { |dir, _| FileUtils.rm_rf(dir) }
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

    # A directory holding exactly the commit, since trekr and rq answer for files on
    # disk: a worktree of the repo that is already there, else a shared clone.
    def snapshot_at(s)
      @snapshots[s] ||= begin
        dir = worktree_at(s) || begin
          own = File.join(@cache, @base_repo.sub("/", "__"), s)
          unless File.directory?(File.join(own, ".git"))
            FileUtils.mkdir_p(File.dirname(own))
            Steps.time("snapshot") { checkout(s, own) }
          end
          FileUtils.touch(own) # prune keeps what is in use
          own
        end
        dir = File.realpath(dir) # trekr and rq report roots resolved (/var -> /private/var)
        # A query on a cold checkout can answer while its first index is still running.
        @trekr.index(dir) if ruby_repo? && @trekr.ok?
        dir
      end
    end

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

    def other_code?
      return @other_code if defined?(@other_code)

      @other_code = @git.files(@head).any? { |f| f.match?(/\.(rs|go|py|tsx?|jsx?|mjs)\z/) && !f.match?(%r{(\A|/)(node_modules|vendor)/}) }
    end

    def ruby_repo?
      return @ruby_repo if defined?(@ruby_repo)

      @ruby_repo = @git.files(@head).any? { |f| f.end_with?(".rb") }
    end

    # ---------- finding refs ----------

    PATH_CHARS = %r{[[:alnum:]_.\-/]}.freeze
    BARE_LINE = %r{(?<![[:alnum:]_/.`\[\-@:])((?:[[:alnum:]_.\-]+/)*[[:alnum:]_.\-]+\.[A-Za-z0-9]+)(\#L(\d+)(?:-L(\d+))?|:(\d+)(?:-(\d+))?)(?![[:alnum:]_`\]\-])}.freeze
    BARE_PATH = %r{(?<![[:alnum:]_/.`\[\-@:\#])((?:[[:alnum:]_.\-]+/)*[[:alnum:]_\-]+\.[A-Za-z0-9]+|(?:[[:alnum:]_.\-]+/)+[[:alnum:]_\-]+)(?![[:alnum:]_/`\]\-]|\.[[:alnum:]])}.freeze

    def analyze(body)
      refs = find_refs(body)
      return refs if @borrowed.all? { |dir, sha| pristine?(dir, sha) }

      # A worktree changed while it was being read: answer again from snapshots.
      @own_only = true
      [@snapshots, @borrowed, @memo].each(&:clear)
      find_refs(body)
    end

    def find_refs(body)
      @body = body
      Markdown.scan(body).flat_map do |site|
        case site.kind
        when :code then [code_ref(site)]
        when :link then [link_ref(site)].compact
        else text_refs(site)
        end
      end
    end

    def new_ref(start, stop, shape)
      nl = start.zero? ? nil : @body.rindex("\n", start - 1)
      Ref.new(start: start, stop: stop, text: @body[start...stop], shape: shape,
              line: @body[0...start].count("\n") + 1, col: start - (nl || -1))
    end

    def code_ref(site)
      code = site.code.strip
      call = code.end_with?("()")
      code = code.delete_suffix("()")
      shape, run = classify(code, call)
      ref = new_ref(site.start, site.stop, shape)
      ref.query = code
      ref.apply(@memo[[:code, code, call]] ||= run.call)
    end

    def text_refs(site)
      text = @body[site.start...site.stop]
      refs = []
      taken = []
      text.to_enum(:scan, BARE_LINE).each do
        m = Regexp.last_match
        first = (m[3] || m[5]).to_i
        last = (m[4] || m[6])&.to_i
        start = site.start + m.begin(0)
        stop = site.start + m.end(0)
        ref = new_ref(start, stop, last ? "range" : "path_line")
        ref.query = m[0]
        # A backtick beside it closes a code span: the author likely meant the path inside one.
        out = if (start.positive? && @body[start - 1] == "`") || @body[stop] == "`"
                left("beside a backtick that closes a code span; check the backticks around it")
              else
                @memo[[:bare, m[0]]] ||= resolve_path(m[1], first, last)
              end
        refs << ref.apply(out)
        taken << (m.begin(0)...m.end(0))
      end
      text.to_enum(:scan, BARE_PATH).each do
        m = Regexp.last_match
        next if taken.any? { |r| r.cover?(m.begin(0)) }

        path = m[1]
        next unless exists_anywhere?(path)

        ref = new_ref(site.start + m.begin(0), site.start + m.end(0), "plain_path")
        ref.query = path
        cand = file_cand(path)
        refs << ref.apply(left("a path in plain text; put it in backticks to link it", [cand]))
      end
      text.to_enum(:scan, Cops::PROSE).each do
        m = Regexp.last_match
        next if taken.any? { |r| r.cover?(m.begin(0)) } || exists_anywhere?(m[0])

        # Prose pairs words with a slash too (`Client/Server`): only a known cop is a ref.
        out = @memo[[:cop, m[0]]] ||= resolve_cop(m[0])
        next unless out.chosen

        ref = new_ref(site.start + m.begin(0), site.start + m.end(0), "cop")
        ref.query = m[0]
        refs << ref.apply(out)
      end
      text.to_enum(:scan, Jira::PROSE).each do
        m = Regexp.last_match
        next if taken.any? { |r| r.cover?(m.begin(0)) } || !(out = ticket(m[0]))

        ref = new_ref(site.start + m.begin(0), site.start + m.end(0), "ticket")
        ref.query = m[0]
        refs << ref.apply(out)
      end
      refs.sort_by(&:start)
    end

    # The shape of a code span and how to resolve it.
    def classify(c, call)
      if (m = c.match(/\A(.+?)(?:#L(\d+)(?:-L(\d+))?|:(\d+)(?:-(\d+))?)\z/)) && path_like?(m[1])
        first = (m[2] || m[4]).to_i
        last = (m[3] || m[5])&.to_i
        return [last ? "range" : "path_line", -> { resolve_path(m[1], first, last) }]
      end
      return ["path", -> { resolve_path(c, nil, nil, strict: c.include?("/") || code_ext?(c)) }] if path_like?(c)
      return ["other", -> { left("not a path, constant or method name") }] if c.empty? || c.start_with?("-")
      return ["other", -> { left("holds spaces, and is not a file at head or base") }] if c.match?(/\s/)
      return ["cop", -> { @memo[[:cop, c]] ||= resolve_cop(c) }] if c.match?(Cops::NAME)
      return ["ticket", -> { ticket(c) }] if c.match?(/\A#{Jira::KEY}\z/) && ticket(c)
      return ["constant", -> { resolve_constant(c.delete_prefix("::")) }] if c.match?(CONST)
      if (m = c.match(QUALIFIED))
        return ["owner_method", -> { resolve_qualified(m[1].delete_prefix("::"), m[2], m[3]) }]
      end
      if (m = c.match(/\A[#.](#{IDENT})\z/))
        return ["bare_method", -> { resolve_bare_ref(m[1], true) }]
      end
      return ["bare_method", -> { resolve_bare_ref(c, call) }] if c.match?(/\A#{IDENT}\z/) && c.match?(/\A[a-z_]/)

      ["other", -> { left("not a path, constant or method name") }]
    end

    # nil unless the key's project is known.
    def ticket(key)
      @memo.fetch([:ticket, key]) do
        sites = @jira.sites(key)
        cands = sites.map { |site| Candidate.new(url: "#{site}/browse/#{key}", tool: "jira") }
        @memo[[:ticket, key]] =
          if cands.size > 1 then ambiguous("#{key[/\A(.+)-/, 1]} is a project on #{cands.size} JIRA sites", cands)
          elsif cands.any? && !@jira.exists?(sites.first, key) then unresolved("#{sites.first} has no ticket #{key}, or hides it")
          elsif cands.any? then linked(cands.first)
          end
      end
    end

    # ---------- outcomes ----------

    def linked(cand, reason = nil)
      Outcome.new(status: "linked", chosen: cand, candidates: [cand], reason: reason)
    end

    def ambiguous(reason, cands)
      Outcome.new(status: "ambiguous", reason: reason, candidates: cands)
    end

    def unresolved(reason, cause: "not_found", where: nil, cands: [])
      Outcome.new(status: "unresolved", reason: reason, cause: cause, where: where, candidates: cands)
    end

    def left(reason, cands = [])
      Outcome.new(status: "left_alone", reason: reason, candidates: cands)
    end

    def existing(status, reason, chosen: nil, cands: [])
      Outcome.new(status: status, reason: reason, chosen: chosen, candidates: chosen ? [chosen, *cands] : cands)
    end

    def cand(side, path, line = nil, tool:, end_line: nil, owner: nil)
      src = @git.lines(sha(side), path)
      Candidate.new(url: blob_url(side, path, line, end_line), repo: repo(side), sha: sha(side), side: side.to_s,
                    path: path, line: line, end_line: end_line, tool: tool, owner: owner,
                    evidence: line && src && src[line - 1]&.strip)
    end

    def file_cand(path)
      on_base = @git.lines(@base, path)
      side = (@changed.key?(path) && @git.lines(@head, path)) || !on_base ? :head : :base
      cand(side, path, tool: "git")
    end

    # A definition trekr or rq found outside this checkout: no URL, just where.
    def outside_cand(d, tool, owner: nil)
      Candidate.new(path: site_s(d), line: d["line"], tool: tool, owner: owner)
    end

    def code_ext?(s)
      CODE_EXT.include?(File.extname(s).delete_prefix(".").downcase)
    end

    def path_like?(s)
      return exists_anywhere?(s) if s.match?(/\s/)
      return false unless s.match?(%r{\A#{PATH_CHARS}+\z}) && !s.start_with?("/")
      return true if s.include?("/") && (code_ext?(s) || exists_anywhere?(s))

      (code_ext?(s) && s.match?(/\A[[:alnum:]_.\-]+\.\w+\z/)) || exists_anywhere?(s)
    end

    def exists_anywhere?(s)
      [@head, @base].any? { |sh| @git.tree(sh).key?(s) }
    end

    # ---------- paths ----------

    def find_path(p)
      [@head, @base].each do |sh|
        return [p] if @git.tree(sh).key?(p)
      end
      both = (@git.files(@head) + @git.files(@base)).uniq
      hits = both.select { |f| f.end_with?("/#{p}") }
      # A short name in a PR description means the PR's own file when only one hit is touched.
      touched = hits.select { |f| @changed.key?(f) }
      touched.size == 1 ? touched : hits
    end

    def submodule_of(p)
      [@head, @base].each do |sh|
        @git.tree(sh).each { |path, type| return path if type == "commit" && (p == path || p.start_with?("#{path}/")) }
      end
      nil
    end

    def resolve_path(p, first, last, strict: true)
      if (sub = submodule_of(p))
        return unresolved("#{p} is in the submodule #{sub}; link it in that repo", cause: "external", where: sub)
      end

      hits = find_path(p)
      if hits.empty?
        return strict ? unresolved("no file #{p} at head or base") : left("not a file at head or base")
      end
      return ambiguous("#{p} names #{hits.size} files", hits.map { |h| file_cand(h) }) if hits.size > 1

      path = hits.first
      return linked(file_cand(path)) unless first

      hi = last || first
      return unresolved("#{p}: the range ends before it starts") if hi < first

      on_head = @git.lines(@head, path)
      on_base = @git.lines(@base, path)
      head_ok = on_head && hi <= on_head.size
      base_ok = on_base && hi <= on_base.size
      side =
        if !@changed.key?(path) then (:base if base_ok)
        elsif head_ok && base_ok && same_place?(path, first, hi) then :base
        elsif head_ok && !base_ok then :head
        elsif base_ok && !head_ok then :base
        end
      return linked(cand(side, path, first, end_line: last, tool: "git")) if side
      return unresolved("#{path} has no line #{hi} at head or base") unless head_ok || base_ok

      cands = [(cand(:base, path, first, end_line: last, tool: "git") if base_ok),
               (cand(:head, path, first, end_line: last, tool: "git") if head_ok)].compact
      where = last ? "#{path}#L#{first}-L#{last}" : "#{path}#L#{first}"
      same = (first..hi).all? { |l| on_head[l - 1] == on_base[l - 1] }
      why = same ? "reads the same at base and head, but the PR changed or moved the code around it" : "differs between base and head"
      ambiguous("#{where} #{why}; which version is meant?", cands)
    end

    # The lines are the same code at the same numbers on both sides: no hunk touches or shifts them.
    def same_place?(path, first, last)
      (first..last).all? { |l| @git.base_line(@base, @head, path, l) == l }
    end

    # ---------- symbols ----------

    def resolve_constant(name)
      segs = name.split("::")
      head_then_base do |side|
        trekr = ruby_constant(name, side) if ruby_repo? && @trekr.ok?
        rq = rq_resolve(name, segs.last, segs[0..-2], side) if other_code? && @rq.ok?
        combine(name, trekr, rq)
      end
    end

    def resolve_qualified(owner, sep, name)
      ref = "#{owner}#{sep}#{name}"
      head_then_base do |side|
        trekr = ruby_method(owner, sep, name, side) if ruby_repo? && @trekr.ok? && sep != "::"
        rq = rq_resolve(ref, name, owner.split(/::|\./), side) if other_code? && @rq.ok?
        combine(ref, trekr, rq)
      end
    end

    # trekr answers for the Ruby, rq for the rest: a name both find is ambiguous,
    # and an answer without a tool the repo needs is incomplete.
    def combine(ref, trekr, rq)
      found = [trekr, rq].compact.reject { |o| o.status == "unresolved" }
      missing = tools_missing
      if missing.any?
        msg = "#{missing.join(" and ")} not found"
        return unresolved(msg, cause: "tool_missing") if found.empty?

        return ambiguous("#{msg}; this answer may be incomplete", found.flat_map(&:candidates))
      end
      if found.empty?
        return [rq, trekr].compact.find { |o| o.cause == "warming" } || trekr || rq || unresolved("no definition of #{ref}")
      end
      return found.first if found.size == 1 || found.map { |o| o.chosen&.url }.uniq.size == 1 && found.first.chosen

      ambiguous("#{ref} is defined in Ruby and in another language", found.flat_map(&:candidates))
    end

    # Head first; base only for code the PR removed, so never while head is still being
    # indexed. Keeps head's reason on a miss.
    def head_then_base
      head = yield(:head)
      return head if head.status != "unresolved" || head.cause == "warming"

      base = yield(:base)
      base.status == "unresolved" ? head : base
    end

    # Constant definitions in the checkout whose full name ends with `name`.
    def constant_sites(dir, name)
      segs = name.split("::")
      rows = @trekr.refs(dir, segs.last).select do |r|
        r["role"] == "definition" && %w[class module constant].include?(r["kind"]) &&
          fqn_of(r, segs.last).split("::").last(segs.size) == segs
      end
      real = rows.reject { |r| r["path"].end_with?(".rbi") }
      (real.empty? ? rows : real).map { |r| r.merge("fqn" => fqn_of(r, segs.last)) }
    end

    def fqn_of(row, last)
      [*Array(row["nesting"]).reverse, last].join("::")
    end

    def ruby_constant(name, side)
      dir = snapshot(side)
      sites = constant_sites(dir, name)
      if sites.empty?
        card = @trekr.card(dir, name)
        return unresolved("trekr finds no constant #{name}") unless card && card["status"] == "resolved"

        d = card["definition"]&.first
        url = doc_url(card["fqn"] || name, nil, false, d, dir)
        return linked(doc_cand(url, card["fqn"] || name)) if url

        return unresolved("#{name} is defined outside the repo", cause: "external", where: site_s(d),
                                                                  cands: d ? [outside_cand(d, "trekr")] : [])
      end
      fqns = sites.map { |s| s["fqn"] }.uniq
      cands = sites.map { |s| cand(side, s["path"], s["line"], tool: "trekr", owner: s["fqn"]) }
      return ambiguous("#{name} matches #{fqns.size} constants", cands) if fqns.size > 1
      return ambiguous("#{fqns.first} is defined in #{sites.size} places", cands) if sites.size > 1

      s = sites.first
      place(side, s["path"], s["line"], name: name.split("::").last, tool: "trekr", owner: s["fqn"])
    end

    def ruby_method(owner, sep, name, side)
      dir = snapshot(side)
      owners = constant_sites(dir, owner).map { |s| s["fqn"] }.uniq
      owners = [owner] if owners.empty?
      defs = []
      cands = []
      owners.each do |fqn|
        card = @trekr.card(dir, "#{fqn}#{sep}#{name}") or next
        case card["status"]
        when "resolved" then defs.concat(Array(card["definition"]).map { |d| d.merge("owner" => card["owner"]) })
        when "ambiguous" then cands.concat(Array(card["definition"]).map { |d| site_cand(side, d, dir, card["owner"]) })
        end
      end
      return ambiguous("#{owner}#{sep}#{name}: trekr is not sure", cands) if cands.any?

      defs.uniq! { |d| [d["root"], d["path"], d["line"]] }
      return unresolved("trekr finds no #{owner}#{sep}#{name}") if defs.empty?
      if defs.size > 1
        return ambiguous("#{owner}#{sep}#{name} matches #{defs.size} definitions", defs.map { |d| site_cand(side, d, dir, d["owner"]) })
      end

      d = defs.first
      # The cited separator says which docs anchor: `.` a class method, `#` an instance method.
      repo_or_doc(d, side, name, d["owner"], sep == ".", dir)
    end

    def site_cand(side, d, dir, owner)
      d["root"] == dir ? cand(side, d["path"], d["line"], tool: "trekr", owner: owner) : outside_cand(d, "trekr", owner: owner)
    end

    def repo_or_doc(d, side, name, owner, singleton, dir)
      if d["root"] == dir
        place(side, d["path"], d["line"], name: name, tool: "trekr", owner: owner)
      elsif (url = doc_url(owner, name, singleton, d, dir))
        linked(doc_cand(url, "#{owner}#{singleton ? "." : "#"}#{name}"))
      else
        unresolved("#{name} is defined outside the repo", cause: "external", where: site_s(d), cands: [outside_cand(d, "trekr", owner: owner)])
      end
    end

    def doc_cand(url, what)
      Candidate.new(url: url, tool: "docs", evidence: "Ruby docs for #{what}")
    end

    def site_s(d)
      d ? "#{d["root"] && File.basename(d["root"])}/#{d["path"]}:#{d["line"]}" : "?"
    end

    # A bare name links only when its spelling marks it as code: `name()`,
    # `#name`/`.name`, or a spelling no English word has (an underscore, a
    # `?!=` suffix, an inner capital). A plain word is prose as often as code.
    def resolve_bare_ref(name, marked)
      return left("an argument or assignment, not a name") if name.end_with?("=") && !ruby_repo?

      o = resolve_bare(name)
      return o if marked || name.match?(/_|[?!=]\z|[a-z][A-Z]/)

      case o.status
      when "linked"
        ambiguous("`#{name}` is a plain word, which prose uses too; write `#{name}()` or `Owner##{name}` to link it", o.candidates)
      when "unresolved"
        o.cause == "not_found" ? left("a plain word, defined in no file this PR touches", o.candidates) : o
      else o
      end
    end

    # A bare method name: a definition in a file the PR touches, else what its
    # call sites in the diff run.
    def resolve_bare(name)
      defs = touched_defs(name)
      return unresolved("#{tools_missing.join(" and ")} not found", cause: "tool_missing") unless defs

      # A test file defines doubles (a fake thread's `join`): only its test methods count on their own.
      real = defs.reject { |d| test_file?(d[:path]) && !name.start_with?("test_") }
      if real.size == 1
        d = real.first
        return place(d[:side], d[:path], d[:line], name: name, tool: d[:tool])
      end
      return ambiguous("#{name} is defined #{real.size} times in the files this PR touches", def_cands(real)) if real.size > 1
      return ambiguous("#{name} is defined only in test code the PR touches", def_cands(defs)) if defs.any?

      ruby_repo? ? bare_call_sites(name) : unresolved("no definition of #{name} in the files this PR touches")
    end

    def def_cands(defs)
      defs.map { |d| cand(d[:side], d[:path], d[:line], tool: d[:tool]) }
    end

    # nil when a tool the touched files need is missing.
    def touched_defs(name)
      @changed.flat_map do |path, st|
        side = st == "D" ? :base : :head
        if path.end_with?(".rb")
          return nil unless @trekr.ok?

          rows = @trekr.symbols(snapshot(side), path).select { |r| r["kind"] == "method" && r["name"] == name }
          tool = "trekr"
        elsif code_ext?(path) && !path.match?(/\.(md|ya?ml|json|toml|lock|txt)\z/)
          return nil unless @rq.ok?

          rows = @rq.symbols(snapshot(side), path).select { |r| r["name"] == name && %w[method function].include?(r["kind"]) }
          tool = "rq"
        else
          rows = []
        end
        rows.map { |r| { side: side, path: path, line: r["line"], tool: tool } }
      end.uniq
    end

    def test_file?(path)
      path.match?(%r{(\A|/)(test|spec)s?/|_(test|spec)\.\w+\z})
    end

    def bare_call_sites(name)
      @touched ||= @git.touched_lines(@base, @head)
      re = /(?<![\w@$:])#{Regexp.escape(name)}(?![\w?!=])/
      targets = []
      cands = []
      seen = 0
      @touched.each do |path, sides|
        next unless path.end_with?(".rb")

        sides.each do |side, lns|
          src = @git.lines(sha(side), path) or next
          lns.each do |ln|
            text = src[ln - 1].to_s
            next if text.lstrip.start_with?("#")

            text.to_enum(:scan, re).each do
              break if seen >= 12

              seen += 1
              col = Regexp.last_match.begin(0) + 1
              dir = snapshot(side)
              a = @trekr.def_at(dir, path, ln, col)
              # snapped_to: the column held no name (a string), so trekr answered a neighbor.
              next unless a && a["under"] == "call" && !a["snapped_to"]

              # Only a resolved receiver counts: a residue's lone candidate is a guess.
              if a["status"] == "resolved" && Array(a["definition"]).size == 1
                targets << [a["definition"].first, a["owner"], a["singleton"], side, dir]
              else
                cs = Array(a["candidates"]).map do |c|
                  Candidate.new(tool: "trekr", owner: c["owner"], path: "#{c["owner"]}#{c["singleton"] ? "." : "#"}#{name}")
                end
                cs = Array(a["definition"]).map { |d| site_cand(side, d, dir, a["owner"]) } if cs.empty?
                cands << ["#{path}:#{ln}", cs]
              end
            end
          end
        end
      end
      if cands.any?
        where, cs = cands.first
        return ambiguous("trekr does not resolve the call at #{where}", cs)
      end
      return unresolved("no definition of #{name} in the files this PR touches, nor a call to it in the diff") if targets.empty?

      keys = targets.uniq { |d, o, s, _| [o, s, d["path"], d["line"]] }
      if keys.size > 1
        return ambiguous("#{name}'s call sites in the diff run different methods",
                         keys.map { |d, o, _s, side, dir| site_cand(side, d, dir, o) })
      end

      d, owner, singleton, side, dir = targets.first
      repo_or_doc(d, side, name, owner, singleton, dir)
    end

    # rq: every language. Exact name, in the scope the ref names (see scope_ok?).
    # A lowercase owner is a module path: when the qualified query finds nothing
    # there, look up the bare name and keep the free functions in that module.
    def rq_resolve(query, name, owner_segs, side)
      dir = snapshot(side)
      found, warm = @rq.query(dir, query)
      rows = rq_matches(found, dir, name, owner_segs)
      if rows.empty? && owner_segs.any? && owner_segs.all? { |o| o.match?(/\A[a-z_]/) }
        found, warm2 = @rq.query(dir, name)
        warm ||= warm2
        rows = rq_matches(found, dir, name, owner_segs)
      end
      cands = rows.flat_map { |r| rq_cands(side, r) }
      if warm
        return unresolved("rq's index of #{short(side)} is still warming; rerun", cause: "warming") if rows.empty?

        return ambiguous("rq's index of #{short(side)} is still warming, so this answer may be incomplete; rerun", cands)
      end
      return if rows.empty?
      return ambiguous("rq: #{query} matches #{rows.size} definitions", cands) if rows.size > 1

      r = rows.first
      if r["declarations"].to_i > 1 || Array(r["also_in"]).any?
        return ambiguous("rq: #{query} is declared #{[r["declarations"].to_i, cands.size].max} times (trait impls, overloads)", cands)
      end

      place(side, r["file"], r["line"], name: name, tool: "rq", owner: r["parent"])
    end

    def rq_matches(rows, dir, name, owner_segs)
      rows.select do |r|
        r["name"] == name && r["root"] == dir && (!ruby_repo? || r["language"] != "ruby") &&
          scope_ok?(r["parent"].to_s.split(/::|\./), r["file"], owner_segs)
      end.uniq { |r| [r["file"], r["line"]] }
    end

    def rq_cands(side, r)
      also = Array(r["also_in"]).map do |a|
        path, line = a.split(/:(?=\d+\z)/)
        cand(side, path, line.to_i, tool: "rq", owner: r["parent"])
      end
      [cand(side, r["file"], r["line"], tool: "rq", owner: r["parent"]), *also]
    end

    # Each owner segment names the definition's enclosing scope. A definition
    # inside a type answers to that type, so the last segment must be its
    # parent; a definition with no parent answers to its module, which is its
    # file's path. (serve::run is the free fn in serve.rs, not Serve::run.)
    def scope_ok?(chain, file, segs)
      return true if segs.empty?
      return segs.all? { |s| path_has?(file, s) } if chain.empty?

      segs.last == chain.last && segs[0...-1].all? { |s| chain.include?(s) || path_has?(file, s) }
    end

    def path_has?(file, seg)
      parts = file.sub(/\.\w+\z/, "").split("/")
      snake = seg.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      parts.include?(seg) || parts.include?(snake)
    end

    # ---------- cops ----------

    def resolve_cop(name)
      %i[head base].each do |side|
        sites = local_cops(side).select { |s| s[:name] == name }
        next if sites.empty?

        return place(side, sites[0][:path], sites[0][:line], name: name.split("/").last, tool: "rubocop", owner: name) if sites.size == 1

        return ambiguous("#{name} is defined in #{sites.size} places", sites.map { |s| cand(side, s[:path], s[:line], tool: "rubocop", owner: name) })
      end

      dept = File.dirname(name)
      known = local_cops(:head).any? { |s| File.dirname(s[:name]) == dept }
      failed = []
      cop_gems(dept).each do |spec|
        index = @cops.index(spec)
        known ||= index["cops"].any? { |n, _| File.dirname(n) == dept }
        cop = index["cops"][name] or next
        return gem_cop(name, cop, index, spec)
      rescue Cops::FetchError => e
        failed << e.message
      end
      return unresolved("no index to look #{name} up in: #{failed.uniq.join("; ")}", cause: "fetch_failed") if failed.any?
      return left("not a path, constant, cop or method name") unless known

      unresolved("no cop #{name} in this repo or #{cop_gems(dept).join(", ")}")
    end

    def gem_cop(name, cop, index, spec)
      where = "#{spec}: #{cop["path"]}:#{cop["line"]}"
      url = cop["docs"] || cop["source"]
      return unresolved("#{name} is defined outside the repo, with no public docs or source", cause: "external", where: where) unless url

      linked(Candidate.new(url: url, repo: index["repo"], path: cop["path"], line: cop["line"], tool: "rubocop", owner: name, evidence: where),
             ("no lockfile pins #{spec.name}; linked at its latest release" unless spec.pinned))
    end

    # The gems to look in, likeliest first, so a hit spares indexing the rest.
    def cop_gems(dept)
      @cop_gems ||= @cops.specs(@git, @head)
      own = dept.split("/").first.downcase
      @cop_gems.sort_by.with_index do |s, i|
        [s.name.delete("_").end_with?("-#{own}") ? 0 : (s.name == "rubocop" ? 1 : 2), i]
      end
    end

    # Cops the repo defines, wherever it keeps them.
    def local_cops(side)
      @local_cops ||= {}
      @local_cops[side] ||= begin
        paths = @git.run("grep", "-lEz", "Cop::|module Cop", sha(side), "--", "*.rb").to_s.split("\0").map { |p| p.delete_prefix("#{sha(side)}:") }
        paths.reject { |p| test_file?(p) }.flat_map do |path|
          Cops.scan(@git.lines(sha(side), path).join("\n")).map { |name, line| { name: name, path: path, line: line } }
        end
      end
    end

    # ---------- placing a target ----------

    # Verify the line names the definition, move it to base when it is unchanged
    # there, build the candidate.
    def place(side, path, line, name:, tool:, owner: nil)
      src = @git.lines(sha(side), path)
      return unresolved("#{path} is not at #{short(side)}") unless src

      text = src[line - 1]
      return unresolved("#{path}:#{line} at #{short(side)} does not mention #{name}") if name && !(text && word?(text, name))

      if side == :head && !@changed.key?(path)
        side = :base
      elsif side == :head && (bl = @git.base_line(@base, @head, path, line)) && @git.lines(@base, path)&.[](bl - 1) == text
        side = :base
        line = bl
      end
      linked(cand(side, path, line, tool: tool, owner: owner))
    end

    def word?(text, name)
      text.match?(/(?<![\w@$])#{Regexp.escape(name)}(?![\w])/)
    end

    def blob_url(side, path, line, end_line = nil)
      anchor = if end_line then "#L#{line}-L#{end_line}"
               elsif line then "#L#{line}"
               end
      "https://github.com/#{repo(side)}/blob/#{short(side)}/#{url_path(path)}#{anchor}"
    end

    # Percent-encodes what a URL path or a Markdown link destination cannot hold
    # (spaces, parentheses, non-ASCII).
    def url_path(path)
      path.split("/", -1).map do |seg|
        seg.gsub(/[^A-Za-z0-9._~!$&'*+,;=:@-]/) { |c| c.bytes.map { |b| format("%%%02X", b) }.join }
      end.join("/")
    end

    # ---------- Ruby docs ----------

    def doc_url(owner, name, singleton, site, dir)
      return unless site && site["root"]

      ruby = @trekr.ruby(dir)
      core = site["root"].include?("/trekr.core/")
      stdlib = ruby["root"] && site["root"] == ruby["root"]
      return unless core || stdlib

      page = "https://docs.ruby-lang.org/en/#{ruby_version(ruby)}/#{owner.gsub("::", "/")}.html"
      name ? "#{page}#method-#{singleton ? "c" : "i"}-#{aref(name)}" : page
    end

    # RDoc's anchor encoding: anything but [A-Za-z0-9_] becomes -XX.
    def aref(name)
      name.gsub(/[^A-Za-z0-9_]/) { |c| format("-%02X", c.ord) }
    end

    def ruby_version(ruby)
      named = @git.lines(@head, ".ruby-version")&.first ||
              @git.lines(@head, ".tool-versions")&.grep(/\Aruby\s/)&.first&.split&.last
      v = named&.strip&.delete_prefix("ruby-") || ruby["version"].to_s
      v.split(".").first(2).join(".")
    end

    # ---------- existing links ----------

    BLOB = %r{\Ahttps://github\.com/([^/]+/[^/]+)/blob/([^/?#]+)/([^?#]*)(\?[^#]*)?(#.*)?\z}.freeze

    def link_ref(site)
      m = site.url.match(BLOB) or return
      repo, rev, path, query, frag = m[1], m[2], m[3], m[4], m[5]
      path = path.b.gsub(/%(\h\h)/) { Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8).scrub
      lines = frag&.match(/\A#L(\d+)(?:C\d+)?(?:-L(\d+)(?:C\d+)?)?\z/)
      first = lines && lines[1].to_i
      last = lines && lines[2]&.to_i
      ref = new_ref(site.start, site.stop, "existing_link")
      ref.query = site.text
      ref.url_start = site.url_start
      ref.url_stop = site.url_stop
      ref.existing = { "url" => site.url, "repo" => repo, "rev" => rev, "path" => path, "line" => first, "end_line" => last }
      ref.apply(check_link(site, repo, rev, path, query, frag, first, last))
    end

    def check_link(site, repo, rev, path, query, frag, first, last)
      ours = [@base_repo, @head_repo].map(&:downcase).include?(repo.downcase)
      return left("links #{repo}, not this PR's repo; not checked") unless ours
      unless rev.match?(/\A[0-9a-f]{7,40}\z/)
        return existing("existing_unpinned", "pinned to #{rev}, a branch or tag that moves; pin a commit sha")
      end

      full = @git.rev(rev)
      return existing("existing_stale", "#{rev} is not in the local clone: force-pushed away, or fetch it") unless full

      src = @git.lines(full, path)
      return existing("existing_wrong", "no #{path} at #{rev}") unless src
      if frag && !first
        return existing("existing_ok", "#{path} exists at #{rev}; the anchor #{frag} is not a line, so not checked") unless frag.start_with?("#L")

        return existing("existing_wrong", "the anchor #{frag} is not a line (#L12) or a range (#L12-L15)")
      end
      return existing("existing_ok", "#{path} exists at #{rev}#{" (#{query})" if query}") unless first

      hi = last || first
      return existing("existing_wrong", "the range #{frag} ends before it starts") if hi < first
      return existing("existing_wrong", "#{path} has #{src.size} lines at #{rev}") if hi > src.size

      sym = link_symbol(site.text)
      return existing("existing_ok", "line #{first} exists at #{rev}; the link text is not a name, so only the line is checked") unless sym

      owner, name = sym
      cited = [*owner, name].join("::")
      defs = definitions(full, path, name, owner)
      if defs.nil?
        if (first..hi).any? { |l| word?(src[l - 1], name) }
          return existing("existing_ok", "#{name} is on the line at #{rev}; no symbols for #{path}, so its owner is not checked")
        end

        return existing("existing_wrong", "#{frag} at #{rev} does not mention #{name}")
      end
      # A range holding the definition, or lines inside its body (the call it makes), are deliberate.
      if defs.any? { |f, l| (first..hi).cover?(f) || (f <= first && hi <= l) }
        return existing("existing_ok", "#{frag} at #{rev} is in #{cited}")
      end

      # rq lists no variables.
      if defs.empty? && owner.empty? && (first..hi).any? { |l| src[l - 1].match?(/\A\s*(?:[\w()]+\s+)*#{Regexp.escape(name)}\s*(?::(?!:)|=(?![=~>]))/) }
        return existing("existing_ok", "#{name} is assigned or declared on the line at #{rev}")
      end

      cands = defs.map { |f, _| link_cand(site.url, repo, full, path, f, src, tool_for(path)) }
      if defs.size == 1 && !last
        fixed = cands.first
        return existing("existing_wrong", "line #{first} (#{src[first - 1].strip.inspect}) -> #{defs[0][0]} (#{fixed.url})", chosen: fixed)
      end
      existing("existing_wrong", "#{frag} at #{rev} is not in #{cited} (#{defs.size} definitions in the file)", cands: cands)
    end

    def tool_for(path)
      path.end_with?(".rb") ? "trekr" : "rq"
    end

    def link_cand(url, repo, full, path, line, src, tool)
      Candidate.new(url: url.sub(/#.*\z/, "") + "#L#{line}", repo: repo, sha: full, path: path, line: line,
                    tool: tool, evidence: src[line - 1]&.strip)
    end

    # [[first_line, last_line], ...] of the file's definitions of `name` in the
    # cited owner's scope at the sha; nil when no tool can outline the file.
    def definitions(full, path, name, owner)
      ruby = path.end_with?(".rb")
      tool = ruby ? @trekr : @rq
      return unless tool.ok?

      rows = tool.symbols(snapshot_at(full), path)
      return if rows.empty?

      rows.select { |r| r["name"] == name && r["line"] }.select do |r|
        chain = ruby ? Array(r["nesting"]).reverse : r["parent"].to_s.split(/::|\./)
        scope_ok?(chain, path, owner)
      end.map { |r| [r["line"], r["end_line"] || r["line"]] }
    end

    # [owner segments, name] a link's text cites, when it is a code span naming a symbol.
    def link_symbol(text)
      t = text.strip
      return unless (m = t.match(/\A(`+)\s*([^`]+?)\s*\1\z/))

      c = m[2].delete_suffix("()")
      return if c.match?(/\s/) || path_like?(c)

      if c.match?(CONST)
        segs = c.delete_prefix("::").split("::")
        [segs[0..-2], segs.last]
      elsif (q = c.match(QUALIFIED))
        [q[1].delete_prefix("::").split(/::|\./), q[3]]
      elsif (q = c.match(/\A[#.]?(#{IDENT})\z/))
        [[], q[1]]
      end
    end

    # ---------- output ----------

    def rewrite(body, refs)
      out = body.dup
      refs.sort_by { |r| -r.start }.each do |r|
        if r.status == "linked"
          out[r.start...r.stop] = "[#{r.text}](#{r.chosen.url})"
        elsif r.status == "existing_wrong" && r.chosen
          out[r.url_start...r.url_stop] = r.chosen.url
        end
      end
      out
    end
  end
end
