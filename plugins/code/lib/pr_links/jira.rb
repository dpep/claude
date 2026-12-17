# frozen_string_literal: true

module PrLinks
  # Which JIRA site a ticket key belongs to. `UTF-8` is spelled like a ticket, so only a
  # known project is one: a repo's ticket URLs, `pr_links jira`, and acli's project list say.
  # Known per repo: what a private one shows must not surface in a public one.
  class Jira
    KEY = /[A-Z][A-Z0-9_]+-[1-9]\d*/.freeze
    PROSE = %r{(?<![[:alnum:]_/.`\-@:\#&=])#{KEY}(?![[:alnum:]_/`@]|-[[:alnum:]]|\.[[:alnum:]])}.freeze
    URL = %r{(https://[\w.-]+(?:/[\w.-]+)*)/browse/([A-Z][A-Z0-9_]+)-\d+}.freeze
    CODE = /^ *(```|~~~).*?(?:^ *\1|\z)|`[^`\n]+`/m.freeze
    STATE = "jira.json"
    DAYS = 7 # between looks at a site's projects
    MERGED = 100
    ALL = "*"

    def self.load
      shape(State.load(STATE))
    end

    def self.update
      State.update(STATE) do |raw|
        yield(raw.replace(shape(raw)))
      end
    end

    # The state without what is not of its shape, since the file is open to editing by hand.
    def self.shape(raw)
      hash = ->(v) { v.is_a?(Hash) ? v : {} }
      lists = ->(v) { hash[v].map { |scope, sites| [scope, hash[sites].select { |_, projects| projects.is_a?(Array) }] }.to_h }
      { "known" => lists[raw["known"]], "ignored" => lists[raw["ignored"]], "scanned" => hash[raw["scanned"]],
        "acli" => hash[raw["acli"]].select { |_, listed| hash[listed]["projects"].is_a?(Array) } }
    end

    # Adds {site => [project, ...]} to a repo or owner.
    def self.learn(scope, found, scanned: false)
      return if found.empty? && !scanned

      fresh = update do |state|
        state["scanned"][scope.downcase] = Time.now.utc.iso8601 if scanned
        merge(state, scope.downcase, found)
      end
      Log.write("jira", "repo" => scope, "learned" => fresh) if fresh.any?
    end

    # Adds to `state` what is not ignored, and returns what was new.
    def self.merge(state, scope, found)
      known = state["known"][scope] || {}
      fresh = found.map do |site, projects|
        wanted = projects.reject { |p| ignored?(state, [scope], site, p) }
        left = wanted - Array(known[site])
        [site, left] if left.any? || (projects.empty? && !known.key?(site))
      end.compact.to_h
      fresh.each { |site, projects| known[site] = (Array(known[site]) + projects).sort }
      state["known"][scope] = known if fresh.any?
      fresh
    end

    # Said by hand, so it outranks an earlier `forget`.
    def self.add(scope, site, projects)
      fresh = update do |state|
        ignored = state["ignored"][scope.downcase] || {}
        ignored[site] = projects.empty? ? [] : Array(ignored[site]) - projects - [ALL]
        merge(state, scope.downcase, site => projects)
      end
      Log.write("jira", "repo" => scope, "learned" => fresh) if fresh.any?
    end

    # Forgets projects, or the whole site, and does not learn them again.
    def self.forget(scope, site, projects)
      update do |state|
        known = state["known"][scope.downcase] || {}
        left = projects.empty? ? [] : Array(known[site]) - projects
        left.empty? ? known.delete(site) : known[site] = left
        state["known"].delete(scope.downcase) if known.empty?
        ignored = state["ignored"][scope.downcase] ||= {}
        ignored[site] = Array(ignored[site]) | (projects.empty? ? [ALL] : projects)
      end
    end

    def self.ignored?(state, scopes, site, project)
      scopes.any? { |s| !(Array(state["ignored"].dig(s, site)) & [ALL, project]).empty? }
    end

    # {site => [project, ...]} of the ticket URLs in a text. One in code is an example.
    def self.urls(text)
      text.gsub(CODE, "").scan(URL).group_by(&:first).map { |site, found| [site, found.map(&:last).uniq] }.to_h
    end

    # `scan`: whether the repo's merged PRs may be read, to learn from.
    def initialize(repo, body, acli:, scan:)
      @repo = repo.downcase
      @cited = self.class.urls(body)
      @acli = acli
      @scan = scan
    end

    # The sites that have the key's project.
    def sites(key)
      project = key[/\A(.+)-/, 1]
      found = known(project)
      found = known(project) if found.empty? && scan
      found = tied.select { |site| listed(site).include?(project) } if found.empty?
      found.reject { |site| self.class.ignored?(state, scopes, site, project) }
    end

    # Reads acli's project list again, and the repo's merged PRs. Says what it could not do.
    def refresh
      state["acli"].delete(acli_site)
      state["scanned"].delete(@repo)
      failed = acli_site && listed(acli_site).empty?
      [("acli is not logged in to JIRA (`acli jira auth login`), so no site's projects were listed" unless acli_site),
       ("acli could not list the projects of #{acli_site}" if failed),
       ("could not read the merged PRs of #{@repo}" if @scan && !scan)].compact
    end

    # false when acli is on the site and says that there is no such ticket.
    def exists?(site, key)
      return true unless acli_site == site

      _, err, st = acli("jira", "workitem", "view", key, "--json")
      st.nil? || st.success? || !err.match?(/not exist|not found|\b404\b/i)
    end

    private

    def state
      @state ||= self.class.load
    end

    def scopes
      [@repo, @repo.split("/").first]
    end

    def evidence
      [@cited, *scopes.map { |s| state["known"][s] || {} }]
    end

    def known(project)
      evidence.flat_map { |sites| sites.select { |_, projects| projects.include?(project) }.keys }.uniq
    end

    def tied
      evidence.flat_map(&:keys).uniq
    end

    def recent?(at)
      at && Time.now - Time.parse(at) < DAYS * 86_400
    rescue ArgumentError, TypeError
      false
    end

    # Once per repo, for a start: after that the PRs it applies to teach it.
    # Merged PRs only: anyone can open one that says PROJ is at their site. Not a bot's:
    # they quote other projects' release notes.
    def scan
      return if !@scan || state["scanned"][@repo]

      @scan = false
      prs = JSON.parse(GitHub.gh("pr", "list", "-R", @repo, "--state", "merged", "--limit", MERGED.to_s, "--search", "browse in:body", "--json", "author,body"))
      found = prs.reject { |pr| pr.dig("author", "is_bot") }.map { |pr| self.class.urls(pr["body"].to_s) }
      self.class.learn(@repo, found.reduce({}) { |all, urls| all.merge(urls) { |_, a, b| a | b } }, scanned: true)
      @state = nil
      true
    rescue TimedOut
      raise
    rescue UsageError, JSON::ParserError
      nil # it is asked again next time
    end

    # The projects acli sees on a site, when that is the site it is logged in to.
    def listed(site)
      cached = state["acli"][site]
      return cached["projects"] if cached && recent?(cached["at"])
      return [] unless acli_site == site

      list = -> { acli("jira", "project", "list", "--paginate", "--json") }
      out, _, st = list.call
      out, _, st = list.call unless st.nil? || st.success? # now and then it fails for no reason
      rows = JSON.parse(st&.success? ? out : "[]")
      rows = rows["values"] || rows["projects"] if rows.is_a?(Hash)
      projects = Array(rows).map { |r| r["key"] if r.is_a?(Hash) }.compact
      return [] if projects.empty?

      state["acli"][site] = { "at" => Time.now.utc.iso8601, "projects" => projects.sort }
      self.class.update { |s| s["acli"][site] = state["acli"][site] }
      projects
    rescue JSON::ParserError
      []
    end

    def acli_site
      return @acli_site if defined?(@acli_site)

      out, _, st = acli("jira", "auth", "status")
      host = out[/[\w-]+\.atlassian\.net/] if st&.success?
      @acli_site = host && "https://#{host}"
    end

    def acli(*args)
      Steps.time("acli") { Steps.capture({}, @acli, *args) }
    rescue SystemCallError
      ["", "", nil]
    end
  end
end
