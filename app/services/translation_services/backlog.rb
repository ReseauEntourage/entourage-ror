module TranslationServices
  # The texts whose translation is missing (the months during which the scraping of translate.google.com failed), under
  # the current rules of Translatable. Shared by the estimate (BackfillEstimate) and the backfill (Backfill).
  #
  # A text is in the scope of the translations when Translatable would translate it: the messages of the groups
  # (actions, outings, neighborhoods, smalltalks), the actions and outings, the neighborhoods, and the messages of the
  # private conversations whose participants read different languages. It MISSES a translation when, for one of the
  # languages it should be translated into (all the languages of Translation::LANGUAGES but the one of its author; for
  # a message of a private conversation, the languages of the other participants that differ from the one of the
  # author), its Translation row does not exist or its field is blank there (Translation.text_presence).
  #
  # The characters of a text are those to send to the service, the unit of the bill: the length of each field, tags
  # removed, once per missing language. Only one row is read per record: the table has no unique index, a duplicate
  # must not count twice.
  #
  # READ ONLY: one READ ONLY transaction per month, with a statement timeout.
  class Backlog
    AUTHOR_LANG = "COALESCE(NULLIF(u.lang, ''), 'fr')".freeze
    PRIVATE_SOURCE = 'ChatMessage/Entourage/conversation (langues différentes)'.freeze

    # billed: the characters to send
    Row = Struct.new(:klass, :id, :created_at, :source, :billed, keyword_init: true)
    # records: the texts of the month in the scope of the translations; incomplete: those that miss a translation
    Line = Struct.new(:month, :source, :records, :incomplete, :billed, keyword_init: true)

    # texts created in [from, to[
    def initialize(from:, to:)
      @from = from
      @to = to
    end

    # @return [Array<Row>] the texts that miss a translation, the most recent first
    def rows
      each_month do |sql|
        select("SELECT * FROM (#{sql}) texts WHERE billed > 0").map do |row|
          Row.new(klass: row['klass'], id: row['id'].to_i, created_at: Time.zone.at(row['ts'].to_f), source: row['source'], billed: row['billed'].to_i)
        end
      end.sort_by { |row| [-row.created_at.to_f, row.klass, -row.id] }
    end

    # @return [Array<Line>] per month (Date of its first day) and source
    def lines
      each_month do |sql, month|
        totals = <<~SQL
          SELECT source, COUNT(*) AS records, COUNT(*) FILTER (WHERE billed > 0) AS incomplete, COALESCE(SUM(billed), 0) AS billed
          FROM (#{sql}) texts
          GROUP BY source
        SQL

        select(totals).map do |row|
          Line.new(month: month, source: row['source'], records: row['records'].to_i, incomplete: row['incomplete'].to_i, billed: row['billed'].to_i)
        end
      end
    end

    # [from, to[ cut at the beginning of each month
    def windows
      bounds = [@from]
      bounds << [bounds.last.next_month.beginning_of_month, @to].min while bounds.last < @to
      bounds.each_cons(2).to_a
    end

    private

    # yields the queries of each source (one row per text: klass, id, ts, source, billed) for each month, in a READ
    # ONLY transaction
    def each_month
      windows.flat_map do |from, to|
        ActiveRecord::Base.transaction do
          connection.execute('SET TRANSACTION READ ONLY')
          connection.execute("SET LOCAL statement_timeout = '#{CostEstimate::STATEMENT_TIMEOUT}'")

          [group_messages(from, to), records('Entourage', from, to), records('Neighborhood', from, to), private_conversations(from, to)]
            .flat_map { |sql| yield sql, from.to_date.beginning_of_month }
        end
      end
    end

    def select sql
      connection.select_all(sql).to_a
    end

    def connection
      ActiveRecord::Base.connection
    end

    def languages
      @languages ||= "ARRAY[#{Translation::LANGUAGES.map { |lang| connection.quote(lang.to_s) }.join(', ')}]::text[]"
    end

    # the text without html tags: what is sent to the service
    def stripped expression
      "regexp_replace(COALESCE(#{expression}, ''), '<[^>]*>|&nbsp;', '', 'g')"
    end

    # Translation.text_presence, in SQL
    def present expression
      "btrim(#{stripped(expression)}) <> ''"
    end

    # the characters to send for `field`: its length once per language (among `langs`, the one of the author excepted)
    # in which the field of the translation row `t` (possibly absent) is blank. 0 when the field itself is blank.
    def billed source_expression, field, langs = languages
      <<~SQL
        (CASE WHEN #{present(source_expression)} THEN char_length(#{stripped(source_expression)}) * (
          SELECT COUNT(*) FROM unnest(#{langs}) AS l(lang)
          WHERE l.lang <> #{AUTHOR_LANG} AND NOT (#{present("(to_jsonb(t) -> l.lang) ->> '#{field}'")})
        ) ELSE 0 END)
      SQL
    end

    def translation type, id
      "LEFT JOIN LATERAL (SELECT * FROM translations WHERE instance_type = '#{type}' AND instance_id = #{id} ORDER BY id LIMIT 1) t ON true"
    end

    def period column, from, to
      "#{column} >= #{connection.quote(from)} AND #{column} < #{connection.quote(to)}"
    end

    # the messages of the groups, not those of the private conversations
    def group_messages from, to
      <<~SQL
        SELECT 'ChatMessage' AS klass, cm.id, extract(epoch FROM cm.created_at) AS ts, m.billed,
          CASE WHEN cm.messageable_type = 'Entourage' THEN 'ChatMessage/Entourage/' || COALESCE(e.group_type, '?')
               ELSE 'ChatMessage/' || cm.messageable_type END AS source
        FROM chat_messages cm
        JOIN users u ON u.id = cm.user_id
        LEFT JOIN entourages e ON cm.messageable_type = 'Entourage' AND e.id = cm.messageable_id
        #{translation('ChatMessage', 'cm.id')}
        CROSS JOIN LATERAL (SELECT #{billed('cm.content', 'content')} AS billed) m
        WHERE #{period('cm.created_at', from, to)} AND cm.content <> '' AND cm.status <> 'deleted'
          AND NOT (cm.messageable_type = 'Entourage' AND e.group_type = 'conversation')
      SQL
    end

    # the actions and outings (not the conversations), the neighborhoods: their fields of Translatable::TRANSLATION_KEYS
    def records type, from, to
      fields = Translatable::TRANSLATION_KEYS.fetch(type.underscore.to_sym).map(&:to_s)

      <<~SQL
        SELECT '#{type}' AS klass, r.id, extract(epoch FROM r.created_at) AS ts, m.billed,
          #{type == 'Entourage' ? "'Entourage/' || r.group_type" : "'#{type}'"} AS source
        FROM #{type.tableize} r
        JOIN users u ON u.id = r.user_id
        #{translation(type, 'r.id')}
        CROSS JOIN LATERAL (SELECT #{fields.map { |field| billed("r.#{field}", field) }.join(' + ')} AS billed) m
        WHERE #{period('r.created_at', from, to)}#{" AND r.group_type <> 'conversation'" if type == 'Entourage'}
      SQL
    end

    # The private conversations whose participants read different languages (see CostEstimate#private_conversations):
    # into the languages of the other participants (accepted, languages of the app only) that differ from the one of
    # the author.
    def private_conversations from, to
      <<~SQL
        WITH mixed AS (
          SELECT DISTINCT jr.joinable_id AS id
          FROM join_requests jr JOIN users x ON x.id = jr.user_id
          WHERE jr.joinable_type = 'Entourage' AND jr.status = 'accepted' AND COALESCE(NULLIF(x.lang, ''), 'fr') <> 'fr'
        )
        SELECT 'ChatMessage' AS klass, cm.id, extract(epoch FROM cm.created_at) AS ts, m.billed, #{connection.quote(PRIVATE_SOURCE)} AS source
        FROM chat_messages cm
        JOIN mixed ON mixed.id = cm.messageable_id
        JOIN entourages e ON e.id = cm.messageable_id AND e.group_type = 'conversation'
        JOIN users u ON u.id = cm.user_id
        #{translation('ChatMessage', 'cm.id')}
        CROSS JOIN LATERAL (
          SELECT array_agg(DISTINCT q.lang) AS langs
          FROM (
            SELECT COALESCE(NULLIF(p.lang, ''), 'fr') AS lang
            FROM join_requests jr JOIN users p ON p.id = jr.user_id
            WHERE jr.joinable_type = 'Entourage' AND jr.joinable_id = e.id AND jr.status = 'accepted' AND p.id <> cm.user_id
          ) q
          WHERE q.lang = ANY(#{languages}) AND q.lang <> #{AUTHOR_LANG}
        ) target
        CROSS JOIN LATERAL (SELECT #{billed('cm.content', 'content', 'target.langs')} AS billed) m
        WHERE cm.messageable_type = 'Entourage' AND #{period('cm.created_at', from, to)}
          AND cm.content <> '' AND cm.status <> 'deleted' AND target.langs IS NOT NULL
      SQL
    end
  end
end
