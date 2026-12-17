# frozen_string_literal: true

module PrLinks
  STATUSES = %w[linked ambiguous unresolved left_alone existing_ok existing_wrong existing_stale existing_unpinned].freeze
  REVIEW = %w[ambiguous unresolved existing_wrong existing_stale existing_unpinned].freeze

  Candidate = Struct.new(:url, :repo, :sha, :side, :path, :line, :end_line, :tool, :evidence, :owner, keyword_init: true) do
    def as_json
      to_h.map { |k, v| [k.to_s, v] }.to_h
    end
  end

  Outcome = Struct.new(:status, :reason, :cause, :candidates, :chosen, :where, keyword_init: true)

  Ref = Struct.new(:start, :stop, :line, :col, :text, :query, :shape, :status, :reason, :cause, :where,
                   :candidates, :chosen, :existing, :url_start, :url_stop, keyword_init: true) do
    def apply(o)
      self.status = o.status
      self.reason = o.reason
      self.cause = o.cause
      self.where = o.where
      self.candidates = Array(o.candidates)
      self.chosen = o.chosen
      self
    end

    # Whether --apply changes the body here.
    def edit?
      status == "linked" || (status == "existing_wrong" && !chosen.nil?)
    end

    def as_json
      {
        "span" => { "line" => line, "col" => col, "text" => text },
        "shape" => shape, "query" => query, "status" => status, "cause" => cause, "reason" => reason,
        "where" => where, "candidates" => candidates.map(&:as_json), "chosen" => chosen&.as_json,
        "existing" => existing
      }
    end
  end
end
