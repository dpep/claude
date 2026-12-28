# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "time"
require "timeout"

# Finds, installs and upgrades the CLIs that installed plugins declare in a
# `dpep-tools.json`. Runs on the Ruby macOS ships (2.6), standard library only.
module DpepTools
  TAP = "dpep/tools"
  HOUR = 3600
  DAY = 24 * HOUR

  Tool = Struct.new(:bin, :formula, :crate, :without, keyword_init: true) do
    def self.parse(row)
      tool = new(bin: row["bin"], formula: row["formula"], crate: row["crate"], without: row["without"])
      tool if [tool.bin, tool.formula].all? { |s| s.to_s.match?(/\A[a-z0-9][a-z0-9_-]*\z/) }
    end

    # Always from the one tap: a plugin's file can't name another source.
    def package
      "#{TAP}/#{formula}"
    end
  end

  # The tools the enabled plugins declare.
  module Declared
    def self.all
      out, status = Open3.capture2("claude", "plugin", "list", "--json", err: File::NULL)
      return [] unless status.success?

      JSON.parse(out).select { |p| p["enabled"] || p["projectEnabled"] }
          .flat_map { |p| read(File.join(p["installPath"].to_s, "dpep-tools.json")) }
          .uniq(&:bin)
    rescue SystemCallError, JSON::ParserError
      []
    end

    def self.read(path)
      return [] unless File.file?(path)

      JSON.parse(File.read(path)).fetch("tools", []).map { |row| Tool.parse(row) }.compact
    rescue JSON::ParserError
      []
    end
  end

  # Where a binary is, and who owns it.
  class Locator
    attr_reader :home

    def initialize(env = ENV)
      @path = env["PATH"].to_s.split(File::PATH_SEPARATOR)
      @home = env["HOME"].to_s
      @prefixes = (env["DPEP_TOOLS_BREW_BINS"] || "/opt/homebrew/bin:/usr/local/bin:/home/linuxbrew/.linuxbrew/bin").split(":")
    end

    # :brew, :other (cargo, a link into a checkout), :off_path or :missing.
    def state(bin)
      found = on_path(bin)
      return off_path_dir(bin) ? :off_path : :missing unless found

      File.realpath(found).include?("/Cellar/") ? :brew : :other
    end

    def off_path_dir(bin)
      (@prefixes + ["#{home}/.cargo/bin", "#{home}/.claude/bin"]).find { |dir| runnable?(dir, bin) }
    end

    def brew
      on_path("brew") || @prefixes.map { |dir| File.join(dir, "brew") }.find { |f| File.executable?(f) }
    end

    private

    def on_path(bin)
      dir = @path.find { |d| runnable?(d, bin) }
      dir && File.join(dir, bin)
    end

    def runnable?(dir, bin)
      file = File.join(dir, bin)
      File.file?(file) && File.executable?(file)
    end
  end

  # The plugin's data directory. The worker alone writes state.json and the
  # hook alone writes session.json, so neither overwrites the other.
  class Store
    LOG_LINES = 1000

    attr_reader :dir

    def initialize(env = ENV)
      @dir = env["CLAUDE_PLUGIN_DATA"] || "#{env['HOME']}/.claude/plugins/data/tools-dpep"
      FileUtils.mkdir_p(@dir)
    end

    def path(name)
      File.join(dir, name)
    end

    def read(name)
      JSON.parse(File.read(path(name)))
    rescue Errno::ENOENT, JSON::ParserError
      {}
    end

    def write(name, data)
      tmp = path("#{name}.#{Process.pid}")
      File.write(tmp, JSON.pretty_generate(data))
      File.rename(tmp, path(name))
    end

    def log(row)
      file = path("log.jsonl")
      lines = File.exist?(file) ? File.readlines(file).last(LOG_LINES - 1) : []
      File.write(file, (lines << "#{JSON.generate({ at: Time.now.iso8601 }.merge(row))}\n").join)
    end

    # Yields holding the only lock; returns false when another process has it.
    def lock(wait: false)
      File.open(path("lock"), File::CREAT | File::RDWR) do |f|
        return false unless f.flock(wait ? File::LOCK_EX : File::LOCK_EX | File::LOCK_NB)

        yield
        true
      end
    end
  end

  # What happened to one tool, and when to try it again.
  module Record
    STUCK = 3 * DAY

    # Failures that go away without anyone doing anything.
    TRANSIENT = /
      already\ (locked|running) | has\ already\ locked | cannot\ lock |
      could\ not\ resolve | couldn't\ (resolve|connect) | failed\ to\ connect |
      timed\ out | timeout | connection\ (refused|reset) | network\ is\ (down|unreachable) |
      spurious\ network\ error | temporary\ failure |
      curl:\ \((5|6|7|18|28|35|52|55|56|92)\) | returned\ error:\ (429|5\d\d)
    /xi.freeze

    def self.success(now)
      { "next" => now + DAY }
    end

    def self.failure(previous, output, version, now)
      kind = output.match?(TRANSIENT) ? "transient" : "broken"
      same = previous["kind"] == kind
      since = same ? previous["since"] : now
      count = same ? previous["failures"] + 1 : 1
      paused = kind == "broken" && count > 1
      daily = paused || (kind == "transient" && count > 1)
      { "kind" => kind, "failures" => count, "since" => since, "paused" => paused, "version" => version,
        "reason" => reason(output), "next" => now + (daily ? DAY : HOUR) }
    end

    def self.reason(output)
      lines = output.lines.map(&:strip).reject(&:empty?)
      (lines.reverse.find { |l| l.match?(/\Aerror:/i) } || lines.last || "no output")[0, 200]
    end

    def self.due?(record, now)
      record.fetch("next", 0) <= now
    end

    def self.stuck?(record, now)
      record["kind"] == "transient" && now - record["since"] >= STUCK
    end
  end

  # Drives Homebrew, one command at a time.
  class Brew
    LIMIT = 30 * 60
    # Keep each run to the tool it names: no update per command, and no
    # upgrade or cleanup of other packages.
    ENVIRONMENT = {
      "HOMEBREW_NO_AUTO_UPDATE" => "1", "HOMEBREW_NO_ENV_HINTS" => "1", "NONINTERACTIVE" => "1",
      "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK" => "1", "HOMEBREW_NO_INSTALL_CLEANUP" => "1"
    }.freeze

    def initialize(path)
      @path = path
    end

    # [ok, output]
    def run(*args)
      out = +""
      Open3.popen2e(ENVIRONMENT, @path, *args, pgroup: true) do |stdin, stdout, wait|
        stdin.close
        begin
          Timeout.timeout(LIMIT) { stdout.each_line { |line| out << line.scrub } }
        rescue Timeout::Error
          Process.kill("TERM", -wait.pid)
          return [false, out << "Error: stopped after #{LIMIT / 60} minutes: timed out\n"]
        end
        [wait.value.success?, out]
      end
    end

    # { version:, outdated: }, or {} when brew doesn't know the formula yet.
    def info(package)
      out, status = Open3.capture2(ENVIRONMENT, @path, "info", "--json=v2", package, err: File::NULL)
      formula = status.success? && JSON.parse(out)["formulae"].first
      formula ? { version: formula.dig("versions", "stable"), outdated: formula["outdated"] } : {}
    rescue JSON::ParserError
      {}
    end
  end

  # Installs what is missing and upgrades what Homebrew owns.
  class Worker
    def initialize(tools, store:, locator:, now: Time.now.to_i)
      @tools = tools
      @store = store
      @locator = locator
      @now = now
      @brew = Brew.new(locator.brew) if locator.brew
    end

    def due
      return [] unless @brew

      records = @store.read("state.json")
      @tools.select do |t|
        %i[brew missing].include?(@locator.state(t.bin)) && Record.due?(records.fetch(t.bin, {}), @now)
      end
    end

    # Everything due, in one pass. `force` ignores schedules and pauses.
    def run(force: false)
      @store.lock(wait: force) do
        tools = force ? @tools : due
        next if tools.empty?

        ok, output = @brew.run("update", "--quiet")
        offline = !ok && output.match?(Record::TRANSIENT)
        tools.each { |tool| offline ? failed(tool, "update", output, nil) : settle(tool, force) }
      end
    end

    private

    def settle(tool, force)
      info = @brew.info(tool.package)
      missing = @locator.state(tool.bin) == :missing
      record = record_for(tool)
      return save(tool, Record.success(@now)) unless missing || info[:outdated]
      return save(tool, record.merge("next" => @now + DAY)) if record["paused"] && !force && record["version"] == info[:version]

      action = missing ? "install" : "upgrade"
      ok, output = @brew.run(action, tool.package)
      return failed(tool, action, output, info[:version]) unless ok

      save(tool, Record.success(@now))
      @store.log(tool: tool.bin, action: action, result: "ok", version: @brew.info(tool.package)[:version])
    end

    def failed(tool, action, output, version)
      record = Record.failure(record_for(tool), output, version, @now)
      save(tool, record)
      @store.log(tool: tool.bin, action: action, result: record["paused"] ? "paused" : record["kind"],
                 version: version, reason: record["reason"], output: output.lines.last(40).join)
    end

    def record_for(tool)
      @store.read("state.json").fetch(tool.bin, {})
    end

    def save(tool, record)
      @store.write("state.json", @store.read("state.json").merge(tool.bin => record))
    end
  end

  # What to tell the user (once per problem) and Claude (every session).
  class Report
    ENABLE = %(echo '{"auto_install":"true"}' | claude plugin configure tools@dpep --values-stdin)

    Notice = Struct.new(:key, :user, :claude)

    def initialize(tools, store:, locator:, auto:, now: Time.now.to_i)
      @tools = tools
      @store = store
      @locator = locator
      @auto = auto
      @now = now
    end

    def notices
      records = @store.read("state.json")
      @tools.map { |tool| notice(tool, records.fetch(tool.bin, {})) }.compact
    end

    # The SessionStart payload, or nil when everything works.
    def payload
      current = notices
      told = @store.read("session.json").fetch("told", [])
      @store.write("session.json", "auto_install" => @auto, "told" => current.map(&:key))
      return if current.empty?

      fresh = current.reject { |n| told.include?(n.key) }.map(&:user)
      out = { "hookSpecificOutput" => { "hookEventName" => "SessionStart",
                                        "additionalContext" => context(current) } }
      out["systemMessage"] = "⚠️  #{fresh.join("\n")}" unless fresh.empty?
      out
    end

    private

    def notice(tool, record)
      state = @locator.state(tool.bin)
      return off_path(tool) if state == :off_path
      return if state == :other
      return failing(tool, record) if @auto && (record["paused"] || Record.stuck?(record, @now))

      missing(tool) if state == :missing
    end

    def off_path(tool)
      dir = @locator.off_path_dir(tool.bin)
      line = %(export PATH="#{dir.sub(/\A#{Regexp.escape(@locator.home)}/, '$HOME')}:$PATH")
      Notice.new("path:#{tool.bin}", "#{tool.bin} is installed in #{dir}, which is not on PATH. Add to your shell profile: #{line}",
                 "#{tool.bin} is installed in #{dir} but that is not on PATH, so #{tool.without}. Do not reinstall it. Fix: add `#{line}` to the shell profile, then restart Claude Code.")
    end

    def failing(tool, record)
      what = record["paused"] ? "failed twice, so automatic installs of it are paused until a new version" : "has been failing for days"
      Notice.new("failing:#{tool.bin}:#{record['version']}",
                 "Installing or upgrading #{tool.bin} #{what}: #{record['reason']}",
                 "Homebrew install or upgrade of #{tool.bin} #{what}: #{record['reason']}. Log: #{@store.path('log.jsonl')}. To retry: `dpep-tools install #{tool.bin}`.")
    end

    def missing(tool)
      if @auto && @locator.brew
        return Notice.new("installing:#{tool.bin}", "#{tool.bin} is not installed. Installing it in the background.",
                          "#{tool.bin} is not installed, so #{tool.without}. A background install is running or scheduled; don't start another. Check it with `dpep-tools status`.")
      end
      command = @locator.brew ? "brew install #{tool.package}" : cargo(tool)
      Notice.new("missing:#{tool.bin}", "#{tool.bin} is not installed, so #{tool.without}. Install it: #{command}",
                 "#{tool.bin} is not installed, so #{tool.without}. With the user's OK: `#{@locator.brew ? "dpep-tools install #{tool.bin}" : command}`.")
    end

    def cargo(tool)
      tool.crate ? "cargo install #{tool.crate}" : "install Homebrew, then brew install #{tool.package}"
    end

    def context(current)
      text = "Command-line tools that plugins need:\n#{current.map { |n| "- #{n.claude}" }.join("\n")}\n" \
             "Say so rather than silently falling back to another tool, but don't raise it unprompted when the work doesn't need it."
      return text if @auto || !@locator.brew

      "#{text} The user can have these installed and upgraded automatically: only if they ask for that, run `#{ENABLE}`."
    end
  end

  module CLI
    USAGE = <<~TEXT
      usage: dpep-tools status          each tool, and anything wrong with it
             dpep-tools install NAME…   install or upgrade now, whatever the settings
    TEXT

    def self.main(argv, env: ENV)
      command, *names = argv
      case command
      when "hook" then hook(env)
      when "work" then work(env)
      when "status" then status(env)
      when "install" then install(names, env)
      else
        warn USAGE
        64
      end
    end

    def self.hook(env)
      tools = Declared.all
      return 0 if tools.empty?

      store = Store.new(env)
      locator = Locator.new(env)
      auto = %w[true 1].include?(env["CLAUDE_PLUGIN_OPTION_AUTO_INSTALL"])
      payload = Report.new(tools, store: store, locator: locator, auto: auto).payload
      puts JSON.generate(payload) if payload
      start_worker(store) if auto && Worker.new(tools, store: store, locator: locator).due.any?
      0
    rescue StandardError => e
      warn "dpep-tools: #{e.class}: #{e.message}"
      0
    end

    # Detached, with no inherited stream: Claude Code waits on a hook's stdout.
    def self.start_worker(store)
      script = File.expand_path("../bin/dpep-tools", __dir__)
      pid = Process.spawn({ "CLAUDE_PLUGIN_DATA" => store.dir }, "ruby", script, "work",
                          in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
      Process.detach(pid)
    end

    def self.work(env)
      store = Store.new(env)
      Worker.new(Declared.all, store: store, locator: Locator.new(env)).run
      0
    rescue StandardError => e
      store&.log(action: "work", result: "crashed", reason: "#{e.class}: #{e.message}")
      1
    end

    def self.status(env)
      store = Store.new(env)
      locator = Locator.new(env)
      records = store.read("state.json")
      auto = store.read("session.json")["auto_install"]
      labels = { brew: "installed by Homebrew", other: "installed another way, left alone",
                 off_path: "installed, but not on PATH", missing: "not installed" }
      puts "automatic installs: #{auto ? 'on' : 'off'}"
      Declared.all.each do |tool|
        record = records.fetch(tool.bin, {})
        trouble = record["reason"] && " (#{record['paused'] ? 'paused' : 'will retry'}: #{record['reason']})"
        puts "#{tool.bin}: #{labels.fetch(locator.state(tool.bin))}#{trouble}"
      end
      puts "log: #{store.path('log.jsonl')}"
      0
    end

    def self.install(names, env)
      declared = Declared.all
      tools = declared.select { |t| names.include?(t.bin) }
      unknown = names - tools.map(&:bin)
      if names.empty? || unknown.any?
        warn "no enabled plugin declares: #{unknown.join(', ')}" if unknown.any?
        warn "known: #{declared.map(&:bin).join(', ')}"
        return 64
      end

      store = Store.new(env)
      locator = Locator.new(env)
      unless locator.brew
        warn "Homebrew not found: https://brew.sh"
        return 1
      end
      ours, theirs = tools.partition { |t| %i[brew missing].include?(locator.state(t.bin)) }
      theirs.each { |t| puts "#{t.bin}: already installed, and not by Homebrew on PATH; left alone" }
      Worker.new(ours, store: store, locator: locator).run(force: true) if ours.any?
      records = store.read("state.json")
      ours.map do |t|
        reason = records.dig(t.bin, "reason")
        puts "#{t.bin}: #{reason || 'ok'}"
        reason
      end.any? ? 1 : 0
    end
  end
end
