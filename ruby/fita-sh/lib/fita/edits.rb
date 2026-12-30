# frozen_string_literal: true

module Fita
  # A rule that takes whole pieces out of a text, before the ones that look for a statement and for what a driver says around
  # it: a piece may have the very words that tell the others what the text is. `insert … values ('ana', 'command {') - duplicate
  # key`, read after the cut, is no longer a statement.
  #
  # So the others read the text twice, as it came and without the pieces, and only what both of them leave stays. It is so for
  # any rule, and none of them has to know the others. Positions are in bytes.
  module Edits
    REDACTED = StatementText::REDACTED

    # A piece of a text and what goes in its place. One that is `whole` is a document: what starts inside it, as a sentence in
    # one of its values, also ends inside it.
    Edit = Struct.new(:from, :to, :instead, :whole) do
      def around?(at) = whole && at >= from && at < to
      def growth = instead.bytesize - (to - from)
    end

    module_function

    # What the block, which is the others, leaves of the text and of the text without the pieces that `rule` takes. It is told
    # whether it took any: a text with a database's log in it is not only the app's.
    def keep_both(text, rule, &)
      edits = rule.call(text)
      return yield(text, false) if edits.empty?

      without = apply(text, edits)
      read = yield text, true
      read_without = yield without, true
      return read_without if read == text

      spans = spans_of(text, read)
      spans_without = spans_of(without, read_without)
      return merge(without, read_without, spans_without, carried(spans, edits)) if spans && spans_without

      plain = without_colours(text)
      plain ? keep_both(plain, rule, &) : REDACTED
    end

    # What any of the readings hides. The block gives, for each one, the text it read and what it left of it: that text is the
    # one that came, or one as long as it, where some words are blank.
    def hide_any(text, &)
      spans = yield(text).map { |own, left| spans_of(own, left) }
      return cut(text, spans.flatten(1)) if spans.all?

      plain = without_colours(text)
      plain ? hide_any(plain, &) : REDACTED
    end

    # The text with an `x` in the place of each byte that is not in `hidden`, which is what a rule left of it.
    def blank_hidden(text, hidden)
      # a mark that was already in the text is no piece of it
      return text if hidden == text

      done = 0
      out = +""
      (spans_of(text, hidden) || []).each do |from, to|
        out << text.byteslice(done, from - done) << ("x" * (to - from))
        done = to
      end
      out << text.byteslice(done, text.bytesize - done)
    end

    # The log of a query goes out without its colours. Only once: what is left of one inside another may be a colour, and each
    # round would read the text again. `nil` when that says nothing new.
    def without_colours(text)
      plain = text.gsub(QueryLog::COLOUR, "")
      plain unless plain == text || plain.match?(QueryLog::COLOUR)
    end

    def apply(text, edits)
      out = +""
      done = 0
      edits.each do |edit|
        out << text.byteslice(done, edit.from - done) << edit.instead
        done = edit.to
      end
      out << text.byteslice(done, text.bytesize - done)
    end

    # Which pieces of `text` are not in `hidden`, where each one became the mark, or `nil` when it is another text.
    def spans_of(text, hidden)
      first, *kept = hidden.split(REDACTED, -1)
      return (text == hidden ? [] : nil) if kept.empty?
      return unless text.start_with?(first)

      last = kept.pop
      at = first.bytesize
      spans = kept.map do |piece|
        found = text.byteindex(piece, at) or return nil
        from = at
        at = found + piece.bytesize
        [from, found]
      end
      finish = text.bytesize - last.bytesize
      spans << [at, finish] if finish >= at && text.end_with?(last)
    end

    # Where the pieces of the text are in the one without the edits. What an edit already took out is left out.
    def carried(spans, edits)
      out = []
      following = 0
      # how much further on a place after the edits already seen is
      by = 0
      spans.each do |from, to|
        at = from
        while (edit = edits[following]) && edit.from < to
          out << [at + by, edit.from + by] if edit.from > at
          at = edit.to > to || edit.around?(from) ? to : [at, edit.to].max
          break if edit.to > to

          by += edit.growth
          following += 1
        end
        out << [at + by, to + by] if to > at
      end
      out
    end

    # The text without what either of the two readings hid.
    def merge(text, read, spans, more)
      inside?(more, spans) ? read : cut(text, spans + more)
    end

    # The text with the mark in the place of the spans, one for the ones that touch.
    def cut(text, spans)
      out = +""
      done = 0
      spans.sort.each do |from, to|
        out << text.byteslice(done, from - done) << REDACTED if from > done || (from.zero? && done.zero?)
        done = [done, to].max
      end
      out << text.byteslice(done, text.bytesize - done)
    end

    # Is each of `more` inside one of `spans`? Both are in order.
    def inside?(more, spans)
      seen = 0
      more.all? do |from, to|
        seen += 1 while spans[seen] && spans[seen][1] < to
        spans[seen] && spans[seen][0] <= from
      end
    end
  end
end
