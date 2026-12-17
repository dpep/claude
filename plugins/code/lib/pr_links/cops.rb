# frozen_string_literal: true

module PrLinks
  # Where each cop is defined and documented, per gem version.
  module Cops
    SEGMENT = /[A-Z][A-Za-z0-9]*/.freeze
    NAME = %r{\A#{SEGMENT}(?:/#{SEGMENT})+\z}.freeze
    PROSE = %r{(?<![[:alnum:]_/.`\[\-@:\#])#{SEGMENT}(?:/#{SEGMENT})+(?![[:alnum:]_/`\]\-]|\.[[:alnum:]])}.freeze
    RUBYGEMS = "https://rubygems.org"
    # Asking rubygems.org about any other gem from a private source would leak its name.
    PUBLIC = /\Arubocop(?:-(?:ast|rails|rspec|rspec_rails|performance|minitest|rake|factory_bot|capybara|thread_safety|sorbet|shopify|graphql|packaging|sequel|i18n|md))?\z/.freeze

    class FetchError < StandardError; end

    # A cop gem at a version: from rubygems.org, or (remote and revision set) a git source.
    Spec = Struct.new(:name, :version, :remote, :revision, :pinned, :private, keyword_init: true) do
      def to_s
        "#{name} #{revision ? revision[0, 7] : version}"
      end

      def key
        "#{name}-#{revision || version}"
      end
    end

    module_function

    # [[cop name, line], ...] of the cops a source file defines. Nesting is read
    # from indentation, so a file using syntax newer than this Ruby still scans.
    def scan(src)
      stack = []
      src.each_line.with_index(1).map do |l, n|
        m = l.match(/\A(\s*)(class|module)\s+((?:::)?[A-Z]\w*(?:::[A-Z]\w*)*)(?:\s*<\s*([\w:]+))?/) or next
        stack.pop while stack.any? && stack.last[0] >= m[1].size
        in_class = stack.any? { |_, kind, _| kind == "class" }
        stack << [m[1].size, m[2], m[3].delete_prefix("::")]
        next if in_class || m[2] == "module" || m[4].nil?

        fqn = stack.map(&:last).join("::")
        name = badge(fqn)
        [name, n] if name.match?(NAME) && !name.start_with?("Cop/") && (fqn.match?(/(\A|::)Cop::/) || m[4].match?(/(\A|::)Cop(::|\z)/))
      end.compact
    end

    # RuboCop::Cop::Badge.for: what RuboCop calls a cop class.
    def badge(fqn)
      parts = fqn.split("::")
      (parts.size >= 4 ? parts.drop(2) : parts.last(2)).join("/")
    end

    # The specs of a Gemfile.lock, but for PATH gems: their cops are the repo's own.
    def locked(lock)
      section = nil
      remotes = []
      revision = nil
      lock.to_s.each_line.map do |l|
        case l.chomp
        when /\A\S/
          section = l.chomp
          remotes = []
          revision = nil
        when /\A  remote: (.+)/ then remotes << Regexp.last_match(1)
        when /\A  revision: (\h+)/ then revision = Regexp.last_match(1)
        when /\A {4}(\S+) \(([^)-]+)/
          name, version = Regexp.last_match.captures
          next if section == "PATH"
          next Spec.new(name: name, version: version, pinned: true, revision: revision, remote: (remotes.first if revision),
                        private: !revision && remotes.any? { |r| r.chomp("/") != RUBYGEMS } && !name.match?(PUBLIC))
        end
        nil
      end.compact
    end

    # Gems a .rubocop.yml names.
    def configured(yml)
      conf = YAML.safe_load(yml.to_s, permitted_classes: [Symbol, Regexp], aliases: true)
      return [] unless conf.is_a?(Hash)

      listed = conf.values_at("require", "plugins").flat_map { |v| v.is_a?(Array) ? v : [v] }.compact
      named = listed.map { |v| v.is_a?(Hash) ? v.keys.first : v }
      (named + (conf["inherit_gem"].is_a?(Hash) ? conf["inherit_gem"].keys : [])).map(&:to_s).grep(/\A[\w-]+\z/)
    rescue Psych::Exception
      []
    end

    # The index of each gem version, built on first use and kept: a released version never changes.
    class Store
      FORMAT = 1
      LATEST_TTL = 86_400

      def initialize(dir, fetch: nil, remote_tags: nil)
        @dir = dir
        @fetch = fetch || method(:http_get)
        @remote_tags = remote_tags || method(:ls_remote)
      end

      # The cop gems a commit uses, at the versions it pins.
      def specs(git, sha)
        file = ->(path) { git.lines(sha, path)&.join("\n") }
        configured = Cops.configured(file.call(".rubocop.yml"))
        cops = ->(name) { (name.include?("rubocop") && name != "rubocop-ast") || configured.include?(name) }
        pinned = Cops.locked(file.call("Gemfile.lock")).select { |s| cops.call(s.name) }
        return pinned if pinned.any?

        declared = ["Gemfile", *git.files(sha).grep(%r{\A[^/]+\.gemspec\z})].flat_map do |f|
          file.call(f).to_s.scan(/^[^#\n]*?(?:gem|dependency)[\s(]+["']([\w-]+)["']/).flatten.select { |n| cops.call(n) }
        end
        return [] if declared.empty? && !git.tree(sha).key?(".rubocop.yml")

        ["rubocop", *declared, *configured].uniq.map do |n|
          # Without a lockfile to say where a gem comes from, only known-public names are looked up.
          Spec.new(name: n, private: !n.match?(PUBLIC))
        end
      end

      # {"cops" => {name => {"path", "line", "source", "docs"}}, ...}, plus "cached".
      def index(spec, refresh: false)
        raise FetchError, "#{spec.name} is not known to be on rubygems.org, so it was not looked up" if spec.private

        spec.version ||= latest(spec.name, refresh)
        path = File.join(@dir, "#{spec.key}.json")
        cached = read(path) unless refresh
        return cached.merge("cached" => true) if cached

        Steps.time("cop index") { create(spec, path, refresh) }.merge("cached" => false)
      end

      private

      # Logged at both ends, so a build that is slow, or was killed, shows.
      def create(spec, path, refresh)
        started = Log.clock
        entry = { "gem" => spec.name, "version" => spec.version, "revision" => spec.revision, "refresh" => refresh || nil }.compact
        Log.write("index", entry.merge("state" => "building"))
        built = build(spec)
        write(path, JSON.generate(built))
        cops = built["cops"]
        Log.write("index", entry.merge("state" => "built", "cops" => cops.size, "with_docs" => cops.count { |_, c| c["docs"] },
                                       "seconds" => (Log.clock - started).round(1)))
        built
      rescue FetchError, TimedOut => e
        Log.write("index", entry.merge("state" => "failed", "error" => e.message, "seconds" => (Log.clock - started).round(1)))
        raise
      end

      def read(path)
        v = JSON.parse(File.read(path))
        v if v["format"] == FORMAT
      rescue SystemCallError, JSON::ParserError
        nil
      end

      def write(path, text)
        FileUtils.mkdir_p(File.dirname(path))
        tmp = "#{path}.tmp#{Process.pid}"
        File.write(tmp, text)
        File.rename(tmp, path)
      end

      def latest(name, refresh)
        path = File.join(@dir, "#{name}.latest")
        return File.read(path) if !refresh && File.file?(path) && Time.now - File.mtime(path) < LATEST_TTL

        version = JSON.parse(Steps.time("cop index") { get!("#{RUBYGEMS}/api/v1/versions/#{name}/latest.json") })["version"]
        raise FetchError, "rubygems.org has no #{name}" if version.nil? || version == "unknown"

        write(path, version)
        version
      end

      def build(spec)
        files, repo, ref = spec.revision ? from_git(spec) : from_gem(spec)
        cops = {}
        files.each do |path, src|
          Cops.scan(src).each do |name, line|
            source = "https://github.com/#{repo}/blob/#{ref}/#{path}#L#{line}" if repo && ref
            cops[name] ||= { "path" => path, "line" => line, "source" => source }
          end
        end
        add_docs(spec, cops) if repo&.start_with?("rubocop/") && !spec.revision
        { "format" => FORMAT, "gem" => spec.name, "version" => spec.version, "revision" => spec.revision,
          "repo" => repo, "ref" => ref, "cops" => cops }
      end

      def from_gem(spec)
        files = {}
        meta = ""
        each_entry(get!("#{RUBYGEMS}/downloads/#{spec.name}-#{spec.version}.gem")) do |name, data|
          meta = gunzip(data) if name == "metadata.gz"
          next unless name == "data.tar.gz"

          each_entry(gunzip(data)) { |path, src| files[path] = utf8(src) if path.match?(%r{\Alib/.*\.rb\z}) }
        end
        uris = utf8(meta).scan(/^\s*(?:source_code_uri|homepage): (\S+)$/).flatten
        uri = uris.sort_by { |u| u.include?("/tree/") ? 0 : 1 }.map { |u| u.match(%r{github\.com/([\w.-]+/[\w.-]+)(?:/tree/([^/\s"']+))?}) }.compact.first
        return [files, nil, nil] unless uri

        repo = uri[1].delete_suffix(".git")
        [files, repo, release_ref(spec, repo, uri[2], files)]
      rescue Gem::Package::Error, Zlib::Error, ArgumentError => e
        raise FetchError, "#{spec}: unreadable gem: #{e.message}"
      end

      # The ref a release was cut from, proven by a file that reads the same there as in the gem.
      def release_ref(spec, repo, named, files)
        path, src = files.find { |_, text| Cops.scan(text).any? }
        return unless path

        tags = @remote_tags.call(repo)
        [named, "v#{spec.version}", spec.version].compact.uniq.find do |ref|
          tags.include?(ref) && utf8(@fetch.call("https://raw.githubusercontent.com/#{repo}/#{ref}/#{path}").to_s) == src
        end
      end

      def from_git(spec)
        repo = spec.remote[%r{github\.com[:/]([^/]+/[^/]+?)(?:\.git)?/?\z}, 1]
        Dir.mktmpdir do |tmp|
          git = Git.new(tmp)
          ok = git.run("init", "-q") && git.run("fetch", "-q", "--depth", "1", spec.remote, spec.revision)
          raise FetchError, "cannot fetch #{spec} from #{spec.remote}" unless ok

          paths = git.files(spec.revision).grep(%r{(\A|/)lib/.*\.rb\z})
          [paths.map { |f| [f, git.lines(spec.revision, f).join("\n")] }.to_h, repo, spec.revision[0, 7]]
        end
      end

      # docs.rubocop.org keeps each minor version; a cop links there only when its page has the anchor.
      def add_docs(spec, cops)
        root = "https://docs.rubocop.org/#{spec.name}/#{spec.version.split(".").first(2).join(".")}"
        cops.group_by { |name, _| File.dirname(name) }.each do |dept, group|
          page = "#{root}/cops_#{dept.downcase.tr("/", "_")}.html"
          ids = @fetch.call(page).to_s.b.scan(/<h[1-6] id="([^"]+)"/).flatten
          group.each do |name, cop|
            id = name.downcase.delete("/")
            cop["docs"] = "#{page}##{id}" if ids.include?(id)
          end
        end
      end

      def each_entry(tar)
        Gem::Package::TarReader.new(StringIO.new(tar)).each { |e| yield e.full_name, e.read.to_s if e.file? }
      end

      def gunzip(data)
        Zlib::GzipReader.new(StringIO.new(data)).read.b
      end

      def utf8(s)
        s.dup.force_encoding(Encoding::UTF_8).scrub
      end

      def get!(url)
        @fetch.call(url) or raise FetchError, "#{url}: not found"
      end

      # The body, or nil on a 404.
      def http_get(url)
        Steps.check! # no time left would read as no limit
        Timeout.timeout(Steps.left) { URI.parse(url).open("rb", open_timeout: 10, read_timeout: 30, &:read) }
      rescue OpenURI::HTTPError => e
        return if e.io.status.first == "404"

        raise FetchError, "#{url}: #{e.message}"
      rescue SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, EOFError => e
        Steps.check!
        raise FetchError, "#{url}: #{e.message}"
      end

      def ls_remote(repo)
        out, err, st = Steps.capture({ "GIT_TERMINAL_PROMPT" => "0" }, "git", "ls-remote", "--tags", "https://github.com/#{repo}.git")
        raise FetchError, "tags of #{repo}: #{err.strip}" unless st.success?

        out.scan(%r{refs/tags/(\S+)$}).flatten
      end
    end
  end
end
