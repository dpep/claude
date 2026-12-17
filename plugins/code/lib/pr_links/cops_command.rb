# frozen_string_literal: true

module PrLinks
  # `pr_links cops`: build the indexes ahead of time, or again.
  module CopsCommand
    module_function

    def run(opts, cache, stdout, stderr)
      store = Cops::Store.new(File.join(cache, "cops"))
      rows = specs(opts, store).map do |spec|
        index = store.index(spec, refresh: opts[:refresh])
        { "gem" => spec.name, "version" => spec.version, "revision" => spec.revision, "cops" => index["cops"].size,
          "with_docs" => index["cops"].count { |_, c| c["docs"] }, "ref" => index["ref"], "cached" => index["cached"], "error" => nil }
      rescue Cops::FetchError => e
        { "gem" => spec.name, "version" => spec.version, "revision" => spec.revision, "error" => e.message }
      end
      case opts[:format]
      when :json then stdout.puts JSON.pretty_generate(rows)
      when :ndjson then rows.each { |r| stdout.puts JSON.generate(r) }
      else rows.each { |r| text(r, stdout, stderr) }
      end
      rows.any? { |r| r["error"] } ? 1 : 0
    end

    # Each argument is a gem or a repo's directory; with none, the current repo.
    def specs(opts, store)
      args = opts[:cops].empty? ? [opts[:dir] || Dir.pwd] : opts[:cops]
      args.flat_map { |arg| File.directory?(arg) && arg !~ /\A[\w-]+\z/ ? repo_specs(arg, store) : gem_spec(arg) }.uniq(&:key)
    end

    def gem_spec(arg)
      m = arg.match(/\A([\w.-]+)(?:@(\d[\w.]*))?\z/) or raise UsageError, "#{arg} is not GEM, GEM@VERSION or a directory"
      Cops::Spec.new(name: m[1], version: m[2], pinned: !m[2].nil?)
    end

    def repo_specs(dir, store)
      top = Git.new(dir).toplevel or raise UsageError, "#{dir} is not in a git checkout; name the gems to index"
      git = Git.new(top)
      found = store.specs(git, git.rev("HEAD"))
      raise UsageError, "no RuboCop gems in #{top}'s Gemfile.lock, Gemfile or gemspec" if found.empty?

      found
    end

    def text(row, stdout, stderr)
      name = [row["gem"], row["revision"] ? row["revision"][0, 7] : row["version"]].compact.join(" ")
      return stderr.puts "#{name}: #{row["error"]}" if row["error"]

      stdout.puts "#{name}: #{row["cops"]} cops, #{row["with_docs"]} with docs#{" (cached)" if row["cached"]}"
    end
  end
end
