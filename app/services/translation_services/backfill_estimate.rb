module TranslationServices
  # What would it cost to translate the history that has no translation (the months during which the scraping of
  # translate.google.com failed)?
  #
  # READ ONLY and AGGREGATES ONLY, like CostEstimate: one READ ONLY transaction per month, a statement timeout, and
  # nothing but counts and sums of lengths comes out (no id, no content, no user).
  #
  # For each record created in a month, and for each language it should be translated into (the rules of Translatable:
  # all the languages of Translation::LANGUAGES but the one of the author; for a message of a private conversation, the
  # languages of the other participants when they differ from the one of the author), the translation is MISSING when
  # the Translation row does not exist or when the field is blank in that language (Translation.text_presence). The
  # characters to send are those of the fields, once per missing language: the same unit as the bill. Only one row is
  # read per record: the table has no unique index, a duplicate must not count twice.
  class BackfillEstimate
    Line = Struct.new(:source, :records, :incomplete, :billed, keyword_init: true)
    Month = Struct.new(:month, :lines, keyword_init: true) do
      def records
        lines.sum(&:records)
      end

      def incomplete
        lines.sum(&:incomplete)
      end

      def billed
        lines.sum(&:billed)
      end
    end

    # @param months complete months before the current one, plus the current one so far
    def self.call(months: 12, now: Time.zone.now)
      new(months: months, now: now).call
    end

    def initialize(months:, now:)
      @months = months
      @now = now
    end

    # @return [Hash] months: [Month], the oldest first; then the cumulative backfill, from the most recent month
    #   back: { months_back => { billed:, cost: } }
    def call
      result = nil

      ActiveRecord::Base.transaction do
        connection.execute('SET TRANSACTION READ ONLY')
        connection.execute("SET LOCAL statement_timeout = '#{CostEstimate::STATEMENT_TIMEOUT}'")

        months = month_starts.map do |start|
          range = [start, [start + 1.month, @now].min]

          Month.new(month: start.to_date, lines: group_messages(*range) + entourages(*range) + neighborhoods(*range) + private_conversations(*range))
        end

        result = { months: months, cumulative: cumulative(months) }
      end

      result
    end

    # the months, the oldest first; the last one is the current month, so far
    def month_starts
      @month_starts ||= (0...@months).map { |ago| (@now - ago.months).beginning_of_month }.reverse
    end

    private

    def connection
      ActiveRecord::Base.connection
    end

    def languages_sql
      @languages_sql ||= "ARRAY[#{Translation::LANGUAGES.map { |lang| connection.quote(lang.to_s) }.join(', ')}]::text[]"
    end

    def supported
      @supported ||= Translation::LANGUAGES.map { |lang| connection.quote(lang.to_s) }.join(', ')
    end

    def author_lang
      "COALESCE(NULLIF(u.lang, ''), 'fr')"
    end

    # the text without html tags: what is sent to the service
    def stripped expression
      "regexp_replace(COALESCE(#{expression}, ''), '<[^>]*>|&nbsp;', '', 'g')"
    end

    def chars expression
      "char_length(#{stripped(expression)})"
    end

    # Translation.text_presence, in SQL
    def present_sql expression
      "btrim(#{stripped(expression)}) <> ''"
    end

    # the number of languages (among `languages`, the one of the author excepted) in which `field` of the translation
    # row `t` (possibly absent) is blank. 0 when the field itself is blank: it is not translated.
    def missing_sql source_expression, field, languages: languages_sql
      <<~SQL.squish
        (CASE WHEN #{present_sql(source_expression)} THEN
          (SELECT COUNT(*) FROM unnest(#{languages}) AS l(lang)
           WHERE l.lang <> #{author_lang} AND NOT (#{present_sql("(to_jsonb(t) -> l.lang) ->> '#{field}'")}))
        ELSE 0 END)
      SQL
    end

    def group_messages from, to
      lines(<<~SQL)
        SELECT
          CASE WHEN cm.messageable_type = 'Entourage' THEN 'ChatMessage/Entourage/' || COALESCE(e.group_type, '?')
               ELSE 'ChatMessage/' || cm.messageable_type END AS source,
          COUNT(*) AS records,
          COUNT(*) FILTER (WHERE m.missing > 0) AS incomplete,
          COALESCE(SUM(m.chars * m.missing), 0) AS billed
        FROM chat_messages cm
        JOIN users u ON u.id = cm.user_id
        LEFT JOIN entourages e ON cm.messageable_type = 'Entourage' AND e.id = cm.messageable_id
        LEFT JOIN LATERAL (SELECT * FROM translations WHERE instance_type = 'ChatMessage' AND instance_id = cm.id ORDER BY id LIMIT 1) t ON true
        CROSS JOIN LATERAL (SELECT #{chars('cm.content')} AS chars, #{missing_sql('cm.content', 'content')} AS missing) m
        WHERE cm.created_at >= #{connection.quote(from)} AND cm.created_at < #{connection.quote(to)}
          AND cm.content <> '' AND cm.status <> 'deleted'
          AND NOT (cm.messageable_type = 'Entourage' AND e.group_type = 'conversation')
        GROUP BY 1
      SQL
    end

    def entourages from, to
      lines(<<~SQL)
        SELECT
          'Entourage/' || e.group_type AS source,
          COUNT(*) AS records,
          COUNT(*) FILTER (WHERE m.missing_title > 0 OR m.missing_description > 0) AS incomplete,
          COALESCE(SUM(m.chars_title * m.missing_title + m.chars_description * m.missing_description), 0) AS billed
        FROM entourages e
        JOIN users u ON u.id = e.user_id
        LEFT JOIN LATERAL (SELECT * FROM translations WHERE instance_type = 'Entourage' AND instance_id = e.id ORDER BY id LIMIT 1) t ON true
        CROSS JOIN LATERAL (SELECT
          #{chars('e.title')} AS chars_title, #{missing_sql('e.title', 'title')} AS missing_title,
          #{chars('e.description')} AS chars_description, #{missing_sql('e.description', 'description')} AS missing_description) m
        WHERE e.created_at >= #{connection.quote(from)} AND e.created_at < #{connection.quote(to)}
          AND e.group_type <> 'conversation'
        GROUP BY 1
      SQL
    end

    def neighborhoods from, to
      lines(<<~SQL)
        SELECT
          'Neighborhood' AS source,
          COUNT(*) AS records,
          COUNT(*) FILTER (WHERE m.missing_name > 0 OR m.missing_description > 0) AS incomplete,
          COALESCE(SUM(m.chars_name * m.missing_name + m.chars_description * m.missing_description), 0) AS billed
        FROM neighborhoods n
        JOIN users u ON u.id = n.user_id
        LEFT JOIN LATERAL (SELECT * FROM translations WHERE instance_type = 'Neighborhood' AND instance_id = n.id ORDER BY id LIMIT 1) t ON true
        CROSS JOIN LATERAL (SELECT
          #{chars('n.name')} AS chars_name, #{missing_sql('n.name', 'name')} AS missing_name,
          #{chars('n.description')} AS chars_description, #{missing_sql('n.description', 'description')} AS missing_description) m
        WHERE n.created_at >= #{connection.quote(from)} AND n.created_at < #{connection.quote(to)}
        GROUP BY 1
      SQL
    end

    # The private conversations whose participants read different languages (see CostEstimate#private_conversations):
    # the languages to translate into are those of the other participants that differ from the one of the author.
    def private_conversations from, to
      lines(<<~SQL)
        WITH mixed AS (
          SELECT DISTINCT jr.joinable_id AS id
          FROM join_requests jr JOIN users x ON x.id = jr.user_id
          WHERE jr.joinable_type = 'Entourage' AND jr.status = 'accepted' AND COALESCE(NULLIF(x.lang, ''), 'fr') <> 'fr'
        )
        SELECT
          'ChatMessage/Entourage/conversation (langues différentes)' AS source,
          COUNT(*) AS records,
          COUNT(*) FILTER (WHERE m.missing > 0) AS incomplete,
          COALESCE(SUM(m.chars * m.missing), 0) AS billed
        FROM chat_messages cm
        JOIN mixed ON mixed.id = cm.messageable_id
        JOIN entourages e ON e.id = cm.messageable_id AND e.group_type = 'conversation'
        JOIN users u ON u.id = cm.user_id
        LEFT JOIN LATERAL (SELECT * FROM translations WHERE instance_type = 'ChatMessage' AND instance_id = cm.id ORDER BY id LIMIT 1) t ON true
        CROSS JOIN LATERAL (
          SELECT array_agg(DISTINCT q.lang) AS langs
          FROM (
            SELECT COALESCE(NULLIF(p.lang, ''), 'fr') AS lang
            FROM join_requests jr JOIN users p ON p.id = jr.user_id
            WHERE jr.joinable_type = 'Entourage' AND jr.joinable_id = e.id AND jr.status = 'accepted' AND p.id <> cm.user_id
          ) q
          WHERE q.lang IN (#{supported}) AND q.lang <> #{author_lang}
        ) target
        CROSS JOIN LATERAL (SELECT #{chars('cm.content')} AS chars,
          #{missing_sql('cm.content', 'content', languages: 'target.langs')} AS missing) m
        WHERE cm.messageable_type = 'Entourage'
          AND cm.created_at >= #{connection.quote(from)} AND cm.created_at < #{connection.quote(to)}
          AND cm.content <> '' AND cm.status <> 'deleted' AND target.langs IS NOT NULL
        GROUP BY 1
      SQL
    end

    def lines sql
      connection.select_all(sql).to_a.map do |row|
        Line.new(source: row['source'], records: row['records'].to_i, incomplete: row['incomplete'].to_i, billed: row['billed'].to_i)
      end
    end

    # the cost of translating the last N months (the most recent first): the free tier is monthly and the backfill
    # is a single month of usage, so it is deducted once
    def cumulative months
      total = 0

      months.reverse.each_with_index.to_h do |month, index|
        total += month.billed

        [index + 1, { billed: total, cost: CostEstimate.cost(total) }]
      end
    end
  end
end
