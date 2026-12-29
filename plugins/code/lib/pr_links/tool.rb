# frozen_string_literal: true

module PrLinks
  class Tool
    attr_reader :bin

    def initialize(bin)
      @bin = bin
      @cache = {}
    end

    def ok?
      return @ok unless @ok.nil?

      @ok = begin
        Steps.time(tool) { Steps.capture(CALLER_ENV, @bin, "--version") }[2].success?
      rescue SystemCallError
        false
      end
    end

    # How the report names it: the tool, and the binary when it is not the default.
    def name
      @bin == tool ? tool : "#{tool} (#{@bin})"
    end

    def tool
      self.class.name.split("::").last.downcase
    end

    # names pr_links as the caller in `rq --usage`; trekr ignores it
    CALLER_ENV = { "RQ_CALLER" => "pr_links" }.freeze

    # [parsed JSON or nil, exit status or nil]
    def call(dir, *args)
      @cache.fetch([dir, args]) do
        @cache[[dir, args]] = begin
          out, _err, st = Steps.time(tool) { Steps.capture(CALLER_ENV, @bin, *args, chdir: dir) }
          v = JSON.parse(out)
          [v.is_a?(Hash) && v["error"] ? nil : v, st.exitstatus]
        rescue JSON::ParserError
          [nil, st&.exitstatus]
        rescue SystemCallError
          @ok = false
          [nil, nil]
        end
      end
    end

    def rows(dir, *args)
      v = call(dir, *args).first
      v.is_a?(Array) ? v : []
    end

    def answer(dir, *args)
      v = call(dir, *args).first
      v.is_a?(Hash) ? v : nil
    end
  end

  class Trekr < Tool
    def card(dir, q)
      answer(dir, q, "--json")
    end

    def refs(dir, name)
      Array(answer(dir, "--refs", name, "--json")&.fetch("references", nil))
    end

    def symbols(dir, path)
      rows(dir, "--symbols", path, "--json")
    end

    def def_at(dir, path, line, col)
      answer(dir, "--def", "#{path}:#{line}:#{col}", "--json")
    end

    def index(dir)
      Steps.time("trekr index") { Steps.capture(CALLER_ENV, @bin, "--index", dir) }
    rescue SystemCallError
      @ok = false
    end

    def ruby(dir)
      status = answer(dir, "--status", "--json") || {}
      (Array(status["checkouts"]).first || {})["ruby"] || {}
    end
  end

  class Rq < Tool
    # [rows, warming]: exit 2 or a `warming` row means the index was still being built.
    def query(dir, q)
      v, st = call(dir, q, "--json", "-l", "0", "--wait", "2m")
      rows = v.is_a?(Array) ? v : []
      [rows, st == 2 || rows.any? { |r| r["warming"] || r["provisional"] }]
    end

    def symbols(dir, path)
      rows(dir, "--symbols", path, "--json")
    end

    # Where the repos it has indexed are: [[OWNER/NAME, directory], ...].
    def checkouts
      rows(Dir.pwd, "--status", "--json").map { |r| [r["repo"].to_s[%r{\Agithub\.com/([^/]+/[^/]+)\z}, 1], r["root"]] }.select(&:all?)
    end
  end
end
