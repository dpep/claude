# frozen_string_literal: true

require_relative "../repos"

# What pr_links reads of trekr's and rq's --json, asked of the real tools through the classes
# that read it. A field renamed or moved fails here, by name, where pr_links would find less.
class PrLinksContractTest < Minitest::Test
  include PrLinksHelper

  def setup
    ENV.update(ENV_VARS.slice("TREKR_DB", "TREKR_USAGE", "RQ_DB"))
    @dir = File.realpath(Repos.widget)
    @trekr = PrLinks::Trekr.new(ENV_VARS["PR_LINKS_TREKR"])
    @rq = PrLinks::Rq.new(ENV_VARS["PR_LINKS_RQ"])
  end

  def teardown
    [@trekr, @rq].each { |tool| assert tool.ok?, tool.trouble }
  end

  def test_trekr_refs
    rows = @trekr.refs(@dir, "Item").map { |r| r.values_at("role", "kind", "nesting", "path", "line") }
    assert_equal [["definition", "class", ["Widget"], "lib/widget.rb", 16], ["definition", "class", nil, "lib/widget.rb", 37]], rows
    assert_equal [], @trekr.refs(@dir, "NoSuchName")
  end

  def test_trekr_card
    card = @trekr.card(@dir, "Widget::Item")
    assert_equal %w[resolved Widget::Item], card.values_at("status", "fqn")
    assert_equal ["lib/widget.rb", 16, @dir], card["definition"][0].values_at("path", "line", "root")

    card = @trekr.card(@dir, "Widget::Item#build")
    assert_equal %w[resolved Widget::Base#build], card.values_at("status", "resolves_to")
    assert_equal ["lib/widget.rb", 7, @dir], card["definition"][0].values_at("path", "line", "root")
  end

  def test_trekr_def
    source = File.readlines(File.join(@dir, "lib/widget.rb"))
    line = source.index { |l| l.strip == "Config = Struct.new(:a)" } + 1
    call = @trekr.def_at(@dir, "lib/widget.rb", line, source[line - 1].index("new") + 1)
    assert_equal ["call", nil], call.values_at("under", "snapped_to")
    assert_includes %w[resolved ambiguous residue], call["status"]
    assert_equal [], %w[definition owner].reject { |field| call.key?(field) } if call["status"] == "resolved"
  end

  def test_symbols
    trekr = @trekr.symbols(@dir, "lib/widget.rb").find { |r| r["name"] == "price" }
    assert_equal ["method", 21, 23], trekr.values_at("kind", "line", "end_line")
    rq = @rq.symbols(@dir, "src.rs").find { |r| r["name"] == "generic" }
    assert_equal ["function", 9, 9], rq.values_at("kind", "line", "end_line")
  end

  def test_trekr_status
    assert_equal [], %w[root version] - @trekr.ruby(@dir).keys
  end

  def test_rq_query
    rows, warming = @rq.query(@dir, "solo")
    refute warming
    assert_equal [["solo", "src.rs", 7, @dir, "rust", "Thing"]], (rows.map { |r| r.values_at("name", "file", "line", "root", "language", "parent") })
    assert_equal [[], false], @rq.query(@dir, "no_such_name")
    shared, = @rq.query(@dir, "go")
    assert(shared.size > 1 || shared[0]["declarations"].to_i > 1 || shared[0]["also_in"], "rq says `go` is declared once: #{shared}")
  end

  def test_rq_checkouts
    @rq.query(@dir, "solo")
    assert_includes @rq.checkouts, ["acme/widget", @dir]
  end
end
