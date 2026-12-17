# frozen_string_literal: true

# RuboCop cops: what a source file defines, which gems a repo uses, the index
# built from a gem, and the link each cop gets. The network is a hash.

require_relative "repos"

class PrLinksCopsTest < Minitest::Test
  include PrLinksHelper

  Cops = PrLinks::Cops

  STYLE = <<~RB
    module RuboCop
      module Cop
        module Style
          # class Commented < Base
          class FooBar < Base
            class Helper < Base
            end
          end
        end
      end
    end
  RB
  LOCK = <<~LOCK
    GIT
      remote: https://github.com/acme/acme-rubocop.git
      revision: 0123456789abcdef
      specs:
        acme-rubocop (0.1.0)
          rubocop

    PATH
      remote: .
      specs:
        rubocop-here (0.1.0)

    GEM
      remote: https://gems.acme.example/
      specs:
        internal-rubocop (2.0.0)
        rubocop (1.60.0)
          rubocop-ast (>= 1.30)
        rubocop-ast (1.30.0)

    GEM
      remote: https://rubygems.org/
      specs:
        nokogiri (1.16.0-arm64-darwin)
        other-rubocop (3.0.0)
  LOCK

  def setup
    @dir = Dir.mktmpdir
    @web = {}
    @requests = []
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def store(tags: [])
    fetch = lambda do |url|
      @requests << url
      @web[url]
    end
    Cops::Store.new(@dir, fetch: fetch, remote_tags: ->(_repo) { tags })
  end

  def tar(files)
    io = StringIO.new("".b)
    Gem::Package::TarWriter.new(io) { |t| files.each { |name, data| t.add_file_simple(name, 0o644, data.bytesize) { |f| f.write(data) } } }
    io.string
  end

  # Publishes a gem whose one cop file is STYLE, from github.com/`repo`.
  def publish(name, version, repo)
    path = "lib/rubocop/cop/style/foo_bar.rb"
    meta = "metadata:\n  source_code_uri: https://github.com/#{repo}/\n"
    @web["https://rubygems.org/downloads/#{name}-#{version}.gem"] =
      tar("metadata.gz" => Zlib.gzip(meta), "data.tar.gz" => Zlib.gzip(tar(path => STYLE)))
    @web["https://raw.githubusercontent.com/#{repo}/v#{version}/#{path}"] = STYLE
  end

  def test_scan_names_cops_as_rubocop_does
    assert_equal [["Style/FooBar", 5]], Cops.scan(STYLE)
    {
      "class RuboCop::Cop::RSpec::Rails::Http < Base" => "RSpec/Rails/Http",
      "module CustomCops\n  class NoSleep < ::RuboCop::Cop::Base" => "CustomCops/NoSleep",
      "module Acme\n  module Cops\n    class NoSleep < RuboCop::Cop::Cop" => "Cops/NoSleep"
    }.each { |src, name| assert_equal [name], Cops.scan(src).map(&:first), src }
    ["class Admin::User < Base", "module RuboCop::Cop\n  class Base < Object"].each { |src| assert_empty Cops.scan(src), src }
  end

  def test_locked_versions_and_where_they_come_from
    by = Cops.locked(LOCK).map { |s| [s.name, s] }.to_h
    assert_equal %w[https://github.com/acme/acme-rubocop.git 0123456789abcdef], [by["acme-rubocop"].remote, by["acme-rubocop"].revision]
    assert_equal %w[1.60.0 1.16.0], [by["rubocop"].version, by["nokogiri"].version]
    refute_includes by, "rubocop-here", "a PATH gem's cops are the repo's own"
    assert_equal %w[internal-rubocop], by.values.select(&:private).map(&:name)
  end

  def test_a_private_gem_is_never_asked_about
    err = assert_raises(Cops::FetchError) { store.index(Cops::Spec.new(name: "internal-rubocop", version: "2.0.0", private: true)) }
    assert_match(/was not looked up/, err.message)
    assert_empty @requests
  end

  def test_index_links_docs_when_the_page_has_the_cop_and_source_at_the_tag
    publish("rubocop", "1.60.0", "rubocop/rubocop")
    @web["https://docs.rubocop.org/rubocop/1.60/cops_style.html"] = '<h2 id="stylefoobar">'
    cop = store(tags: ["v1.60.0"]).index(Cops::Spec.new(name: "rubocop", version: "1.60.0"))["cops"]["Style/FooBar"]
    assert_equal "https://docs.rubocop.org/rubocop/1.60/cops_style.html#stylefoobar", cop["docs"]
    assert_equal "https://github.com/rubocop/rubocop/blob/v1.60.0/lib/rubocop/cop/style/foo_bar.rb#L5", cop["source"]
  end

  # A tag whose file differs from the gem's would put the link on the wrong line.
  def test_index_has_no_source_when_the_tag_does_not_match_the_gem
    publish("rubocop-acme", "1.0", "acme/cops")
    @web["https://raw.githubusercontent.com/acme/cops/v1.0/lib/rubocop/cop/style/foo_bar.rb"] = "# moved\n#{STYLE}"
    cop = store(tags: ["v1.0"]).index(Cops::Spec.new(name: "rubocop-acme", version: "1.0"))["cops"]["Style/FooBar"]
    assert_nil cop["source"]
  end

  def test_index_is_built_once_until_refreshed
    publish("rubocop-acme", "1.0", "acme/cops")
    spec = -> { Cops::Spec.new(name: "rubocop-acme", version: "1.0") }
    s = store(tags: ["v1.0"])
    refute s.index(spec.call)["cached"]
    before = @requests.size
    assert s.index(spec.call)["cached"]
    assert_equal before, @requests.size
    refute s.index(spec.call, refresh: true)["cached"]
    assert_operator @requests.size, :>, before
  end

  # Two projects on different versions, one cache: each is indexed at its own.
  def index_log
    PrLinks::Log.tail(1000).select { |r| r["event"] == "index" && r["gem"] == @gem }
  end

  def test_log_says_when_an_index_is_being_built_and_how_it_went
    @gem = "rubocop-log#{Process.pid}"
    publish(@gem, "1.0", "acme/cops")
    spec = Cops::Spec.new(name: @gem, version: "1.0")
    started = nil
    building = Cops::Store.new(@dir, fetch: ->(url) { started ||= index_log; @web[url] }, remote_tags: ->(_) { ["v1.0"] })
    building.index(spec)
    assert_equal ["building"], started.map { |r| r["state"] }, "logged before the first download"
    building.index(spec)
    assert_equal %w[building built], index_log.map { |r| r["state"] }, "a cached index is not a build"
    assert_equal [1, 0], index_log.last.values_at("cops", "with_docs")
    building.index(spec, refresh: true)
    assert_equal [true, true], index_log.last(2).map { |r| r["refresh"] }
    assert_raises(Cops::FetchError) { building.index(Cops::Spec.new(name: @gem, version: "2.0")) }
    assert_equal "failed", index_log.last["state"]
    assert_match(/not found/, index_log.last["error"])
  end

  def test_a_silent_server_cannot_outlast_the_timeout
    server = TCPServer.new("127.0.0.1", 0)
    PrLinks::Steps.start
    PrLinks::Steps.limit(0.3)
    started = PrLinks::Log.clock
    assert_raises(PrLinks::TimedOut) { Cops::Store.new(@dir).send(:http_get, "http://127.0.0.1:#{server.addr[1]}/") }
    assert_operator PrLinks::Log.clock - started, :<, 5
  ensure
    PrLinks::Steps.start
    server.close
  end

  def test_primes_several_repos_at_their_own_versions
    dirs = { "one" => "1.60.0", "two" => "1.70.0" }.map do |name, version|
      Repos.build("cops-#{name}") do |d|
        Repos.write(d, "Gemfile.lock" => "GEM\n  remote: https://rubygems.org/\n  specs:\n    rubocop (#{version})\n")
        Repos.commit(d, "base")
      end
    end
    %w[1.60.0 1.70.0].each { |v| index_file("rubocop-#{v}", {}) }
    out, err, = Open3.capture3(ENV_VARS.merge("PR_LINKS_CACHE" => @dir), BIN, "cops", *dirs, dirs[0], "--json")
    assert_equal [["1.60.0", true], ["1.70.0", true]], JSON.parse(out).map { |r| r.values_at("version", "cached") }, err
  end

  # --- links ---

  # A repo with a cop of its own, pinning rubocop and a custom gem.
  def cop_repo
    Repos.build("cops") do |d|
      Repos.git(d, "remote", "add", "origin", "git@github.com:acme/cops.git")
      Repos.write(d, "Gemfile.lock" => "GEM\n  remote: https://rubygems.org/\n  specs:\n    rubocop (1.60.0)\n    rubocop-shopify (3.1.0)\n",
                     "lib/rubocop/cop/acme/no_sleep.rb" => "module RuboCop::Cop::Acme\n  class NoSleep < Base\n  end\nend\n")
      Repos.git(d, "update-ref", "refs/remotes/origin/main", Repos.commit(d, "base"))
      Repos.git(d, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
    end
  end

  def index_file(name, cops)
    path = File.join(@dir, "cops", "#{name}.json")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate("format" => Cops::Store::FORMAT, "repo" => "x/y", "cops" => cops))
  end

  def refs(body)
    index_file("rubocop-1.60.0", "Style/Foo" => { "path" => "a.rb", "line" => 1, "source" => "https://s/foo", "docs" => "https://d/foo" })
    index_file("rubocop-shopify-3.1.0", "Lint/Bar" => { "path" => "b.rb", "line" => 2, "source" => "https://s/bar", "docs" => nil })
    out, err, = Open3.capture3(ENV_VARS.merge("PR_LINKS_CACHE" => @dir), BIN, "-C", cop_repo, "--json", stdin_data: body)
    JSON.parse(out)["refs"].map { |r| [r["span"]["text"], [r["status"], r.dig("chosen", "url")]] }.to_h
  rescue JSON::ParserError
    flunk err
  end

  def test_links_standard_custom_and_local_cops
    found = refs("`Style/Foo`, `Lint/Bar`, `Acme/NoSleep`, and Style/Foo in prose.\n")
    assert_equal ["linked", "https://d/foo"], found["`Style/Foo`"]
    assert_equal ["linked", "https://s/bar"], found["`Lint/Bar`"], "no docs page: the source"
    assert_equal ["linked", "https://d/foo"], found["Style/Foo"]
    status, url = found["`Acme/NoSleep`"]
    assert_equal "linked", status
    assert_match(%r{/acme/cops/blob/\h+/lib/rubocop/cop/acme/no_sleep.rb#L2\z}, url)
  end

  def test_no_download_starts_after_the_deadline
    server = TCPServer.new("127.0.0.1", 0)
    PrLinks::Steps.start
    PrLinks::Steps.limit(0.001)
    sleep 0.01
    assert_raises(PrLinks::TimedOut) { PrLinks::Cops::Store.new(@dir).send(:http_get, "http://127.0.0.1:#{server.addr[1]}/") }
    assert_nil server.accept_nonblock(exception: false).then { |r| r unless r == :wait_readable }
  ensure
    PrLinks::Steps.start
    server.close
  end

  def test_only_a_known_department_makes_a_missing_cop_worth_reporting
    found = refs("`Style/Typo`, `Admin/Users`, and the Client/Server split\n")
    assert_equal({ "`Style/Typo`" => ["unresolved", nil], "`Admin/Users`" => ["left_alone", nil] }, found)
  end
end
