# frozen_string_literal: true

module PrLinks
  # A small CommonMark scanner: finds the places a ref may live (code spans,
  # inline links, plain prose) and skips everything rendered verbatim or owned
  # by markup (fences, indented code, HTML, autolinks, reference links and
  # definitions, images, blockquotes). Offsets are character indexes into the text.
  module Markdown
    Site = Struct.new(:kind, :start, :stop, :code, :text, :url, :url_start, :url_stop, keyword_init: true)

    BLOCK_TAGS = %w[address article aside base basefont blockquote body caption center col colgroup dd details
                    dialog dir div dl dt fieldset figcaption figure footer form frame frameset h1 h2 h3 h4 h5 h6
                    head header hr html iframe legend li link main menu menuitem nav noframes ol optgroup option
                    p param search section summary table tbody td tfoot th thead title tr track ul].freeze
    VERBATIM_TAGS = %w[a code pre kbd samp tt var].freeze
    ATTR = /\s+[A-Za-z_:][\w.:-]*(?:\s*=\s*(?:[^\s"'=<>`]+|'[^']*'|"[^"]*"))?/.freeze
    OPEN_TAG = %r{<[A-Za-z][A-Za-z0-9-]*(?:#{ATTR})*\s*/?>}.freeze
    CLOSE_TAG = %r{</[A-Za-z][A-Za-z0-9-]*\s*>}.freeze
    PUNCT = /[!-\/:-@\[-`{-~]/.freeze

    module_function

    def scan(text)
      labels = text.scan(/^ {0,3}\[((?:[^\]\\^]|\\.)(?:[^\]\\]|\\.)*)\]:/).map { |(l)| label(l) }
      sites = []
      each_block(text) { |from, to| inline(text, from, to, labels, sites) }
      sites
    end

    def label(s)
      s.strip.downcase.gsub(/\s+/, " ")
    end

    # Yields [from, to) of each run of prose lines that inline markup can span.
    def each_block(text)
      fence = nil
      html_end = nil
      prev = :blank
      list_indent = nil
      block = nil
      flush = lambda do
        yield(*block) if block
        block = nil
      end
      pos = 0
      text.each_line do |raw|
        from = pos
        pos += raw.size
        line = raw.chomp
        to = from + line.size
        if fence
          fence = nil if line.match?(/\A\s*#{Regexp.escape(fence[0])}{#{fence[1]},}\s*\z/)
          next
        end
        if html_end
          if html_end == :blank
            if line.strip.empty?
              html_end = nil
              prev = :blank
            end
          elsif line.match?(html_end)
            html_end = nil
          end
          next
        end
        if line.strip.empty?
          flush.call
          prev = :blank
          next
        end
        indent = line[/\A[ \t]*/].gsub("\t", "    ").size
        if (m = line.match(/\A\s*(`{3,}|~{3,})(.*)\z/)) && !(m[1][0] == "`" && m[2].include?("`"))
          flush.call
          fence = [m[1][0], m[1].size]
          prev = :fence
          next
        end
        # Indented code cannot interrupt a paragraph; inside a list item it starts
        # four columns past the item's text.
        if indent >= 4 && %i[blank code].include?(prev) && !(list_indent && indent < list_indent + 4)
          flush.call
          prev = :code
          next
        end
        if line.match?(/\A {0,3}>/) || (prev == :quote && block.nil?)
          flush.call
          prev = :quote
          next
        end
        if indent < 4 && (cond = html_start(line.lstrip, block.nil?))
          flush.call
          rest = line.lstrip[2..].to_s
          html_end = cond unless cond != :blank && rest.match?(cond)
          prev = :html
          next
        end
        # Strictly a definition cannot interrupt a paragraph; one that reads like a definition is left alone anyway.
        if indent < 4 && line.match?(/\A {0,3}\[(?!\^)(?:[^\]\\]|\\.)+\]:/)
          flush.call
          prev = :refdef
          next
        end
        if (m = line.match(/\A(\s*)([-*+]|\d{1,9}[.)])(\s+|\z)/))
          flush.call
          gap = m[3].size.between?(1, 4) ? m[3].size : 1
          list_indent = m[1].size + m[2].size + gap
          block = [from, to]
        elsif line.match?(/\A {0,3}(?:\#{1,6}(?:\s|\z)|\|)/) || line.match?(/\A {0,3}\[\^[^\]]+\]:/)
          # Headings and table rows are one-line blocks; a footnote starts a new one.
          flush.call
          block = [from, to]
          flush.call
        else
          list_indent = nil if indent.zero? && prev == :blank
          block ? block[1] = to : block = [from, to]
        end
        prev = :para
      end
      flush.call
    end

    # The end condition of the HTML block `line` opens, or nil.
    def html_start(line, para_free)
      return %r{</(?:script|pre|style|textarea)>}i if line.match?(/\A<(?:script|pre|style|textarea)(?:\s|>|\z)/i)
      return /-->/ if line.start_with?("<!--")
      return /\?>/ if line.start_with?("<?")
      return /\]\]>/ if line.start_with?("<![CDATA[")
      return />/ if line.match?(/\A<![A-Za-z]/)

      m = line.match(%r{\A</?([A-Za-z][A-Za-z0-9-]*)(?:\s|/?>|\z)})
      return :blank if m && BLOCK_TAGS.include?(m[1].downcase)
      return :blank if para_free && line.match?(/\A(?:#{OPEN_TAG}|#{CLOSE_TAG})\s*\z/)

      nil
    end

    def inline(text, from, to, labels, sites)
      i = from
      plain = from
      emit = lambda do |upto|
        sites << Site.new(kind: :text, start: plain, stop: upto) if upto > plain
      end
      while (i = text.index(/[\\`<!\[hw]/, i)) && i < to
        c = text[i]
        if c == "\\"
          i += i + 1 < to && text[i + 1].match?(PUNCT) ? 2 : 1
        elsif c == "`"
          n = run(text, i, to)
          close = code_close(text, i + n, n, to)
          if close
            emit.call(i)
            sites << Site.new(kind: :code, start: i, stop: close + n, code: code_content(text[i + n...close]))
            i = plain = close + n
          else
            i += n
          end
        elsif c == "<"
          stop = html_inline(text, i, to)
          if stop
            emit.call(i)
            i = plain = stop
          else
            i += 1
          end
        elsif c == "!"
          kind, stop, = text[i + 1] == "[" ? bracket(text, i + 1, to, labels) : nil
          if kind
            emit.call(i)
            i = plain = stop
          else
            i += 1
          end
        elsif c == "["
          kind, stop, info = bracket(text, i, to, labels)
          if kind
            emit.call(i)
            if kind == :link
              sites << Site.new(kind: :link, start: i, stop: stop, text: info[:text], url: info[:url],
                                url_start: info[:url_start], url_stop: info[:url_stop])
            end
            i = plain = stop
          else
            i += 1
          end
        elsif (i == from || !text[i - 1].match?(/[[:alnum:]_]/)) && (m = text.match(%r{\G(?:https?://|www\.)[^\s<]*}, i))
          emit.call(i)
          i = plain = [i + m[0].size, to].min
        else
          i += 1
        end
      end
      emit.call(to)
    end

    def run(text, i, to)
      n = 0
      n += 1 while i + n < to && text[i + n] == "`"
      n
    end

    # Start of the backtick run of exactly n that closes a code span, or nil.
    def code_close(text, j, n, to)
      while (k = text.index("`", j)) && k < to
        m = run(text, k, to)
        return k if m == n

        j = k + m
      end
      nil
    end

    def code_content(raw)
      c = raw.gsub(/\r?\n/, " ")
      c.size >= 2 && c.start_with?(" ") && c.end_with?(" ") && !c.strip.empty? ? c[1...-1] : c
    end

    # An autolink, comment or tag at i: where it ends. <code>-like tags run to
    # their closing tag, since what they hold renders verbatim.
    def html_inline(text, i, to)
      m = text.match(/\G<[A-Za-z][A-Za-z0-9.+-]{1,31}:[^<>\s]*>/, i) ||
          text.match(%r{\G<[A-Za-z0-9.!\#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9][A-Za-z0-9.-]*>}, i)
      return i + m[0].size if m && i + m[0].size <= to

      if text[i, 4] == "<!--"
        k = text.index("-->", i + 4)
        return k && k + 3 <= to ? k + 3 : nil
      end
      if (m = text.match(/\G#{OPEN_TAG}/, i))
        stop = i + m[0].size
        return nil if stop > to

        name = m[0][/\A<([A-Za-z0-9-]+)/, 1].downcase
        if VERBATIM_TAGS.include?(name) && !m[0].end_with?("/>") && (name != "a" || m[0].match?(/\shref\s*=/i))
          close = text.match(%r{</#{name}\s*>}i, stop)
          stop = close && close.end(0) <= to ? close.end(0) : to
        end
        return stop
      end
      m = text.match(/\G#{CLOSE_TAG}/, i)
      m && i + m[0].size <= to ? i + m[0].size : nil
    end

    # What a `[` at i opens: [:link, stop, info] for an inline link,
    # [:protect, stop] for a reference link or footnote, nil for plain brackets.
    def bracket(text, i, to, labels)
      if text[i + 1] == "^" && (k = text.index("]", i)) && k < to
        return [:protect, k + 1]
      end

      close = bracket_close(text, i, to) or return
      if text[close + 1] == "(" && (dest = destination(text, close + 1, to))
        return [:link, dest[:stop], dest.merge(text: text[i + 1...close])]
      end
      if text[close + 1] == "[" && (k = text.index("]", close + 2)) && k < to
        return [:protect, k + 1]
      end
      return [:protect, close + 1] if labels.include?(label(text[i + 1...close]))

      nil
    end

    def bracket_close(text, i, to)
      depth = 0
      j = i
      while j < to
        case text[j]
        when "\\"
          j += 2
          next
        when "`"
          n = run(text, j, to)
          close = code_close(text, j + n, n, to)
          j = close ? close + n : j + n
          next
        when "["
          depth += 1
        when "]"
          depth -= 1
          return j if depth.zero?
        end
        j += 1
      end
      nil
    end

    # An inline link's `(destination "title")` starting at p: its URL and end.
    def destination(text, p, to)
      j = p + 1
      j += 1 while j < to && text[j].match?(/\s/)
      if text[j] == "<"
        k = text.index(">", j)
        return unless k && k < to && !text[j...k].include?("\n")

        url_start = j + 1
        url_stop = k
        j = k + 1
      else
        url_start = j
        depth = 0
        while j < to
          ch = text[j]
          break if ch.match?(/\s/)

          if ch == "\\"
            j += 2
            next
          end
          if ch == "("
            depth += 1
          elsif ch == ")"
            break if depth.zero?

            depth -= 1
          end
          j += 1
        end
        url_stop = j
      end
      j += 1 while j < to && text[j].match?(/\s/)
      if (closer = { '"' => '"', "'" => "'", "(" => ")" }[text[j]])
        k = text.index(closer, j + 1)
        return unless k && k < to

        j = k + 1
        j += 1 while j < to && text[j].match?(/\s/)
      end
      return unless text[j] == ")"

      { url: text[url_start...url_stop], url_start: url_start, url_stop: url_stop, stop: j + 1 }
    end
  end
end
