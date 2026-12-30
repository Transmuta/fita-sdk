# frozen_string_literal: true

module Fita
  # How the rules of `DriverText` are put together (`contract/driver_text.json`, `readings_about`). What comes first is what the
  # text is, and they read it in that order. But where a statement ends is not always certain: a value may have a quote nobody
  # escaped, or a database's error in it, and a text may be many logs, one after the other. So each rule also reads, alone, the
  # text as it came, and what any of the readings hides is hidden.
  module Readings
    module_function

    # `logged` says that the text has the log of a command in it.
    def hide(text, known, logged)
      signed = DriverText.signed?(text)
      return text unless signed || known.query || QueryLog.may_be?(text)

      text = text.gsub(DriverText::COLOUR, "") if text.include?(DriverText::COLOURED)
      return any(text, known, logged, signed) unless known.query

      # a text that is only a row goes first: a value in it could be taken for the start of a query
      QueryLog.hide_row(text) || QueryLog.hide_opening(any(text, known, logged, signed))
    end

    def any(text, known, logged, signed)
      in_order = in_order(text, known, signed)
      # most texts have neither a value nor a statement, and are read once
      return text if in_order == text && !text.match?(StatementText::FIRST_WORD)

      joined = logged || in_order != text
      Edits.hide_any(text) do |own|
        alone(own, known, signed, joined) << [own, own == text ? in_order : in_order(own, known, signed)]
      end
    end

    # What each rule leaves of the text, on its own, and of the text read in other ways.
    def alone(text, known, signed, joined)
      mysql = mysql?(text, known)
      said = DriverText.said(text)
      # a value in a sentence may have `params: [` in it, which takes what is after it, a query with values too
      told = Edits.blank_hidden(text, said)
      # in standard SQL a backslash escapes nothing: the quote after it closes the value
      standard = text.gsub(/\\(?=')/, "x")
      logs = QueryLog.hide(text, known, mysql, only_leads: true)
      readings = [[text, said], [text, logs], *statements(text, known, signed, joined, mysql)]
      readings << [told, in_order(told, known, signed)] unless told == text
      return readings if standard == text

      readings.push([standard, in_order(standard, known, signed)], *statements(standard, known, signed, joined, mysql))
    end

    # The rules that read a statement, whose end is the uncertain one.
    def statements(text, known, signed, joined, mysql)
      # as though the statements with more words before the table weren't any: what follows them may be read otherwise
      plainer = StatementText.blank_words(text)
      readings = [
        StatementText.hide(text, mysql),
        StatementText.before_error(text, mysql, to_last: true),
        QueryLog.hide_each(text, known, mysql, joined)
      ].map { |left| [text, left] }
      plainer == text ? readings : readings << [plainer, in_order(plainer, known, signed)]
    end

    def in_order(text, known, signed)
      return once(text, known, signed) unless known.query

      # knowing the logger never hides less: its rules read what is left of the text after all the others
      once(once(text, Known::Facts.new(known.mysql, false, known.gorm), signed), known, true)
    end

    def once(text, known, signed)
      mysql = mysql?(text, known)
      return QueryLog.hide(text, known, mysql) unless signed

      first = DriverText::Sentences.new
      out = queries(text, known, mysql, first)
      out = queries(DriverText.said(out, first.rest), known, mysql) if first.rest.positive?
      DriverText.lines_of(DriverText.said(out))
    end

    def mysql?(text, known) = known.mysql || DriverText.mysql?(text)

    # The text without the values in its queries.
    def queries(text, known, mysql, sentences = nil)
      # the object before anything reads the statement in it as one of a sentence
      out = StatementText.hide(QueryFields.hide(text, mysql, sentences), mysql, sentences)
      QueryLog.hide(out, known, mysql, sentences)
    end
  end
end
