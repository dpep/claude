# frozen_string_literal: true

module PrLinks
  # What the hook does with a PR: "on" links it, "report" only says what could be
  # linked, "off" ignores it. The most specific of repo, owner and default wins.
  module Settings
    MODES = %w[on report off].freeze
    SCOPE = %r{\A[\w.-]+(?:/[\w.-]+)?\z}.freeze

    module_function

    def path
      File.join(ENV["XDG_CONFIG_HOME"] || File.expand_path("~/.config"), "pr_links", "config.json")
    end

    def load
      return {} unless File.file?(path)

      conf = JSON.parse(File.read(path))
      raise UsageError, "#{path}: not of the form {\"auto\": MODE, \"scopes\": {SCOPE: MODE}}" unless conf.is_a?(Hash) && (conf["scopes"].nil? || conf["scopes"].is_a?(Hash))

      modes = [conf["auto"], *(conf["scopes"] || {}).values].compact
      raise UsageError, "#{path}: a mode is one of #{MODES.join(", ")}" unless (modes - MODES).empty?

      conf
    rescue JSON::ParserError => e
      raise UsageError, "#{path}: #{e.message}"
    end

    def mode(repo)
      conf = load
      scopes = conf["scopes"] || {}
      scopes[repo.downcase] || scopes[repo.downcase.split("/").first] || conf["auto"] || "report"
    end

    def set(mode, scope)
      conf = load
      scope ? (conf["scopes"] ||= {})[scope.downcase] = mode : conf["auto"] = mode
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.pretty_generate(conf) + "\n")
    end
  end
end
