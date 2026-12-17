# frozen_string_literal: true

module PrLinks
  # One JSON object per run, hook decision, cop index build's start and end, and JIRA
  # project learned. Never the body.
  module Log
    MAX = 1_048_576

    module_function

    def path
      File.join(ENV["XDG_STATE_HOME"] || File.expand_path("~/.local/state"), "pr_links", "log.jsonl")
    end

    # Keeps the current file and the one before it.
    def write(event, fields)
      FileUtils.mkdir_p(File.dirname(path))
      File.rename(path, "#{path}.1") if File.size?(path).to_i > MAX
      File.open(path, "a", 0o600) { |f| f.write(JSON.generate({ "at" => Time.now.utc.iso8601, "event" => event }.merge(fields)) + "\n") }
    rescue SystemCallError, JSON::GeneratorError
      nil # logging never fails a run
    end

    def tail(count)
      ["#{path}.1", path].select { |f| File.file?(f) }.flat_map { |f| File.readlines(f) }.last(count).map do |l|
        JSON.parse(l)
      rescue JSON::ParserError
        nil
      end.compact
    end

    def clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
