# frozen_string_literal: true

module Fita
  # Where the logs of a query start in one text: at what the ORM writes before the query, or before its parameters. What has
  # no query after it, where an app may write it, isn't one. It only goes forward, and positions are in bytes.
  class QueryLeads
    # `parameters` is what comes after the query, `engine` is SQLAlchemy's line with the parameters alone.
    Lead = Struct.new(:start, :finish, :parameters, :engine, :gorm)

    def initialize(text, query)
      @text = text
      @query = query
      @scanner = StringScanner.new(text)
      @starts = StatementText::Starts.new(text)
      @seek = DriverText::Seeker.new(text)
      # the next one of each kind, and whether there may be another further on
      @next = [nil, nil]
      @more = [text.match?(QueryLog::ANY_LEAD), text.include?("] ")]
    end

    # The first one from `at` on, or `nil`.
    def at(at)
      2.times do |kind|
        next unless @more[kind] && (@next[kind].nil? || @next[kind].start < at)

        @next[kind] = kind.zero? ? of_query(at) : of_engine(at)
        @more[kind] = !@next[kind].nil?
      end
      @next.select { |lead| lead && lead.start >= at }.min_by(&:start)
    end

    private

    def of_engine(at)
      return unless @text.byteindex(QueryLog::ENGINE, at)

      start, finish = Regexp.last_match.byteoffset(0)
      Lead.new(start, finish, nil, true, false)
    end

    def of_query(at)
      if at.zero? && @text.match?(QueryLog::RAILS)
        return Lead.new(0, @text.match(QueryLog::RAILS).byteoffset(0)[1], nil, false, false)
      end

      while @text.byteindex(QueryLog::LEAD, at)
        found = Regexp.last_match
        start, at = found.byteoffset(0)
        next if QueryLog.repeated?(@text, at) || !query?(found, at)

        return Lead.new(start, at, parameters(found), false, found[0].include?("[rows:"))
      end
    end

    # Is there a query after what the ORM writes?
    def query?(found, at)
      _, certain, sequelize, sqlite, django, sequel = found.to_a
      return true if certain

      start = QueryLog.past_comments(@text, @seek, at)
      return true if @starts.at?(start) || QueryLog.misspelt_at?(@text, start) || (django && after?("; alias=", start))

      any_word = @query || sequelize || sqlite || sequel || (django && after?("; args=", start))
      any_word ? QueryLog.verb?(@text, start) : false
    end

    def after?(mark, start) = @seek.at(mark, start) < @text.bytesize

    def parameters(found)
      if found[2] then QueryLog::AFTER_QUERY
      elsif found[4] then QueryLog::ARGS
      elsif found[5] then QueryLog::PREPARED
      end
    end
  end
end
