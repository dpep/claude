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

    # Why its answers cannot be used.
    def trouble
      @trouble || "#{name} not found"
    end

    # How the report names it: the tool, and the binary when it is not the default.
    def name
      @bin == tool ? tool : "#{tool} (#{@bin})"
    end

    def tool
      self.class.name.split("::").last.downcase
    end

    # Names pr_links as the caller in `rq --usage` and `trekr --usage`: trekr reads rq's variable.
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

    # rq answers a miss with an object whose status says why.
    def rows(dir, *args)
      read(dir, *args) { |v| v.is_a?(Hash) && v["status"] ? [] : (v if v.is_a?(Array)) } || []
    end

    def answer(dir, *args)
      read(dir, *args) { |v| v if v.is_a?(Hash) }
    end

    private

    # What the block takes from an answer, or nil when there is none. One it takes nothing from
    # ends the tool's use: read as empty, it would say that code which exists does not.
    def read(dir, *args)
      v = call(dir, *args).first
      return if v.nil?

      yield(v) || begin
        @ok = false
        @trouble = "#{name} answers `#{args.join(" ")}` in a form pr_links does not know (upgrade #{tool}, or the code plugin)"
        nil
      end
    end
  end

  class Trekr < Tool
    def card(dir, q)
      answer(dir, q, "--json")
    end

    def refs(dir, name)
      read(dir, "--refs", name, "--json") { |v| v["references"] if v.is_a?(Hash) } || []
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
      args = [dir, q, "--json", "-l", "0", "--wait", "2m"]
      rows = rows(*args)
      [rows, call(*args).last == 2 || rows.any? { |r| r["warming"] || r["provisional"] }]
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
