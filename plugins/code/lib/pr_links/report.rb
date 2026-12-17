# frozen_string_literal: true

module PrLinks
  module Report
    module_function

    def summary(refs, tools_missing, warnings, exit_code)
      counts = PrLinks::STATUSES.map { |s| [s, refs.count { |r| r.status == s }] }.to_h
      { "refs" => refs.size }.merge(counts).merge("tools_missing" => tools_missing, "warnings" => warnings, "exit" => exit_code)
    end

    def text(io, refs, sides, warnings, explain:)
      sides.each do |name, s|
        io.puts "#{name} #{s["short"]} in #{s["repo"]}: #{s["from"]}#{" (not pushed: its links 404 until it is)" unless s["pushed"]}"
      end
      if explain
        refs.each { |r| explain_ref(io, r) }
      else
        grouped(io, refs)
      end
      warnings.each { |w| io.puts "warning: #{w}" }
    end

    # What is left for someone to decide.
    def decisions(refs, warnings)
      io = StringIO.new
      grouped(io, refs.select { |r| REVIEW.include?(r.status) && !r.edit? })
      warnings.each { |w| io.puts "warning: #{w}" }
      io.string.strip
    end

    def grouped(io, refs)
      by = refs.group_by(&:status)
      section(io, "linked", by["linked"]) do |rs|
        rs.group_by { |r| [r.text, r.chosen.url] }.map { |(t, u), g| "#{t} -> #{u}#{" (x#{g.size})" if g.size > 1}" }
      end
      fixed, wrong = Array(by["existing_wrong"]).partition(&:chosen)
      section(io, "fixed existing link", fixed) { |rs| rs.map { |r| "#{r.query}: #{r.reason}" } }
      section(io, "ambiguous (link by hand)", by["ambiguous"]) { |rs| rs.map { |r| "#{r.text}: #{r.reason}#{cands(r)}" } }
      Array(by["unresolved"]).group_by(&:cause).sort_by { |c, _| c.to_s }.each do |cause, rs|
        section(io, "unresolved (#{cause.tr("_", " ")})", rs) do |g|
          g.map { |r| "#{r.text}: #{r.reason}#{" [#{r.where}]" if r.where}" }.uniq
        end
      end
      section(io, "existing link looks wrong", wrong) { |rs| rs.map { |r| "#{r.text}: #{r.reason}#{cands(r)}" } }
      section(io, "existing link stale", by["existing_stale"]) { |rs| rs.map { |r| "#{r.text}: #{r.reason}" } }
      section(io, "existing link unpinned", by["existing_unpinned"]) { |rs| rs.map { |r| "#{r.text}: #{r.reason}" } }
      ok = Array(by["existing_ok"])
      io.puts "existing links verified: #{ok.size}" if ok.any?
      left = Array(by["left_alone"]).group_by(&:reason)
      left.each { |reason, rs| io.puts "left alone (#{reason}): #{rs.map(&:text).uniq.join(" ")}" }
    end

    def section(io, title, refs)
      return if refs.nil? || refs.empty?

      io.puts "#{title}:"
      yield(refs).each { |l| io.puts "  #{l}" }
    end

    def cands(ref)
      c = ref.candidates.map { |x| cand_s(x) }.uniq
      more = c.size > 10 ? "\n      (+#{c.size - 10} more)" : ""
      c.any? ? "\n      #{c.first(10).join("\n      ")}#{more}" : ""
    end

    def cand_s(c)
      where = c.url || c.path
      c.evidence && c.tool != "docs" ? "#{where}  #{c.evidence.inspect}" : where.to_s
    end

    def explain_ref(io, r)
      io.puts "#{r.text} (line #{r.line}, col #{r.col}): #{r.shape}, #{r.status}#{" (#{r.cause})" if r.cause}"
      io.puts "  reason: #{r.reason}" if r.reason
      io.puts "  where: #{r.where}" if r.where
      r.candidates.each do |c|
        mark = r.chosen && c.url == r.chosen.url ? "*" : "-"
        io.puts "  #{mark} #{[c.tool, c.side, c.owner, c.url || c.path].compact.join(" ")}"
        io.puts "      #{c.evidence.inspect}" if c.evidence
      end
    end
  end
end
