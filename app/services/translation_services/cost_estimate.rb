module TranslationServices
  # How many characters would we send to Google Cloud Translation, and what would it cost?
  #
  # READ ONLY and AGGREGATES ONLY: one transaction in READ ONLY mode with a statement timeout, and nothing
  # but counts and sums of lengths comes out (no id, no content, no user). Safe to run on production by the
  # person who owns that decision: `rake translations:cost_estimate`.
  #
  # The unit billed by the API is the character sent, so what is counted is what Translatable would send:
  #   - the text of the translatable fields (chat message: content; action/outing: title + description;
  #     neighborhood: name + description), the html tags of the descriptions removed;
  #   - once per target language: the languages of Translation::LANGUAGES (6 today), minus the language of the
  #     author when it is one of them (an author whose language is not one of them, e.g. "pt", is translated
  #     into all of them).
  #
  # Chat messages are split by where they are written. The private conversations ("Entourage/conversation")
  # are translated only into the languages of the other participants, when they differ from the one of the
  # author: they are estimated apart (see #private_conversations), as well as the broadcasts (the same text
  # sent to thousands of conversations) translated once per language.
  class CostEstimate
    PRICE_PER_MILLION = 20.0 # USD, Cloud Translation Basic (v2), https://cloud.google.com/translate/pricing
    FREE_CHARACTERS_PER_MONTH = 500_000
    STATEMENT_TIMEOUT = '120s'.freeze
    PRIVATE_SOURCE = 'ChatMessage/Entourage/conversation'.freeze
    SMALLTALK_SOURCE = 'ChatMessage/Smalltalk'.freeze
    # a translation rewritten later than this after its creation is the sign of an edited record
    EDIT_DELAY = '5 minutes'.freeze

    Line = Struct.new(:source, :kind, :records, :characters, :billed, keyword_init: true)
    # lines: what is translated today; private_lines: the private conversations of participants of different
    # languages, per type of message; broadcasts: those texts, each translated once per language
    Month = Struct.new(:month, :lines, :private_lines, :broadcasts, keyword_init: true)

    def self.call(months: 3, now: Time.zone.now)
      new(months: months, now: now).call
    end

    def initialize(months:, now:)
      @months = months
      @now = now
    end

    # @return [Hash] months: [Month], edits: { 'Entourage' => { total:, edited: } }, user_languages: { 'fr' => n },
    #   scenarios: { name => { average_monthly_billed:, average_monthly_cost: } }
    def call
      result = nil

      ActiveRecord::Base.transaction do
        connection.execute('SET TRANSACTION READ ONLY')
        connection.execute("SET LOCAL statement_timeout = '#{STATEMENT_TIMEOUT}'")

        months = month_starts.map do |start|
          range = [start, start + 1.month]
          private_lines, broadcasts = private_conversations(*range)

          Month.new(month: start.to_date, lines: lines(*range), private_lines: private_lines, broadcasts: broadcasts)
        end
        result = {
          months: months,
          edits: edits(month_starts.first, month_starts.last + 1.month),
          user_languages: user_languages,
          scenarios: scenarios(months)
        }
      end

      result
    end

    # the complete months before the current one, the oldest first
    def month_starts
      @month_starts ||= (1..@months).map { |ago| (@now - ago.months).beginning_of_month }.reverse
    end

    # the cost of a number of characters in a month: the first 500 000 are free
    def self.cost characters
      [characters - FREE_CHARACTERS_PER_MONTH, 0].max * PRICE_PER_MILLION / 1_000_000.0
    end

    private

    def connection
      ActiveRecord::Base.connection
    end

    def supported
      @supported ||= Translation::LANGUAGES.map { |lang| connection.quote(lang.to_s) }.join(', ')
    end

    # the number of languages a text is translated into
    def targets_sql
      "CASE WHEN COALESCE(NULLIF(u.lang, ''), 'fr') IN (#{supported}) THEN #{Translation::LANGUAGES.size - 1} ELSE #{Translation::LANGUAGES.size} END"
    end

    def text_sql expression
      "char_length(regexp_replace(COALESCE(#{expression}, ''), '<[^>]*>', '', 'g'))"
    end

    def lines from, to
      chat_messages(from, to) + entourages(from, to) + neighborhoods(from, to)
    end

    def chat_messages from, to
      select_lines(<<~SQL)
        SELECT
          CASE WHEN cm.messageable_type = 'Entourage' THEN 'ChatMessage/Entourage/' || COALESCE(e.group_type, '?')
               ELSE 'ChatMessage/' || cm.messageable_type END AS source,
          cm.message_type AS kind,
          #{targets_sql} AS targets,
          COUNT(*) AS records,
          SUM(#{text_sql('cm.content')}) AS characters
        FROM chat_messages cm
        JOIN users u ON u.id = cm.user_id
        LEFT JOIN entourages e ON cm.messageable_type = 'Entourage' AND e.id = cm.messageable_id
        WHERE cm.created_at >= #{connection.quote(from)} AND cm.created_at < #{connection.quote(to)}
          AND cm.content <> '' AND cm.status <> 'deleted'
        GROUP BY 1, 2, 3
      SQL
    end

    def entourages from, to
      select_lines(<<~SQL)
        SELECT
          'Entourage/' || e.group_type AS source,
          '' AS kind,
          #{targets_sql} AS targets,
          COUNT(*) AS records,
          SUM(#{text_sql('e.title')} + #{text_sql('e.description')}) AS characters
        FROM entourages e
        JOIN users u ON u.id = e.user_id
        WHERE e.created_at >= #{connection.quote(from)} AND e.created_at < #{connection.quote(to)}
          AND e.group_type <> 'conversation'
        GROUP BY 1, 2, 3
      SQL
    end

    def neighborhoods from, to
      select_lines(<<~SQL)
        SELECT
          'Neighborhood' AS source,
          '' AS kind,
          #{targets_sql} AS targets,
          COUNT(*) AS records,
          SUM(#{text_sql('n.name')} + #{text_sql('n.description')}) AS characters
        FROM neighborhoods n
        JOIN users u ON u.id = n.user_id
        WHERE n.created_at >= #{connection.quote(from)} AND n.created_at < #{connection.quote(to)}
        GROUP BY 1, 2, 3
      SQL
    end

    # The private conversations whose participants read different languages, as Translatable translates them:
    # into the languages of the other participants that differ from the one of the author.
    # A pair of different languages needs a participant whose language is not French (the default): the
    # query starts from those, so it does not walk through all the conversations.
    # @return [Array] the lines (one per type of message), and the line of the broadcast texts counted once
    #   per language
    def private_conversations from, to
      diff = <<~SQL
        WITH mixed AS (
          SELECT DISTINCT jr.joinable_id AS id
          FROM join_requests jr JOIN users x ON x.id = jr.user_id
          WHERE jr.joinable_type = 'Entourage' AND jr.status = 'accepted' AND COALESCE(NULLIF(x.lang, ''), 'fr') <> 'fr'
        ), diff AS (
          SELECT cm.message_type AS kind, cm.content AS content, t.langs AS langs,
                 #{text_sql('cm.content')} AS characters
          FROM chat_messages cm
          JOIN mixed ON mixed.id = cm.messageable_id
          JOIN entourages e ON e.id = cm.messageable_id AND e.group_type = 'conversation'
          JOIN users u ON u.id = cm.user_id
          CROSS JOIN LATERAL (
            SELECT array_agg(DISTINCT q.lang) AS langs
            FROM (
              SELECT COALESCE(NULLIF(p.lang, ''), 'fr') AS lang
              FROM join_requests jr JOIN users p ON p.id = jr.user_id
              WHERE jr.joinable_type = 'Entourage' AND jr.joinable_id = e.id AND jr.status = 'accepted' AND p.id <> cm.user_id
            ) q
            WHERE q.lang IN (#{supported}) AND q.lang <> COALESCE(NULLIF(u.lang, ''), 'fr')
          ) t
          WHERE cm.messageable_type = 'Entourage'
            AND cm.created_at >= #{connection.quote(from)} AND cm.created_at < #{connection.quote(to)}
            AND cm.content <> '' AND cm.status <> 'deleted' AND t.langs IS NOT NULL
        )
      SQL

      lines = connection.select_all(diff + <<~SQL).to_a.map do |row|
        SELECT kind, COUNT(*) AS records, SUM(characters) AS characters, SUM(characters * cardinality(langs)) AS billed
        FROM diff GROUP BY kind
      SQL
        Line.new(source: PRIVATE_SOURCE, kind: row['kind'], records: row['records'].to_i, characters: row['characters'].to_i, billed: row['billed'].to_i)
      end

      broadcasts = connection.select_all(diff + <<~SQL).first
        SELECT COUNT(*) AS records, COALESCE(SUM(characters), 0) AS characters, COALESCE(SUM(characters), 0) AS billed
        FROM (SELECT DISTINCT content, characters, unnest(langs) AS lang FROM diff WHERE kind = 'broadcast') distinct_texts
      SQL

      [lines, Line.new(source: PRIVATE_SOURCE, kind: 'broadcast', records: broadcasts['records'].to_i, characters: broadcasts['characters'].to_i, billed: broadcasts['billed'].to_i)]
    end

    # one Line per (source, kind): the rows grouped by number of targets are summed, billed = characters x targets
    def select_lines sql
      connection.select_all(sql).to_a.group_by { |row| [row['source'], row['kind']] }.map do |(source, kind), rows|
        Line.new(
          source: source,
          kind: kind,
          records: rows.sum { |row| row['records'].to_i },
          characters: rows.sum { |row| row['characters'].to_i },
          billed: rows.sum { |row| row['characters'].to_i * row['targets'].to_i }
        )
      end
    end

    # how many translations were rewritten after their creation (an edited record is translated again)
    def edits from, to
      connection.select_all(<<~SQL).to_a.to_h { |row| [row['instance_type'], { total: row['total'].to_i, edited: row['edited'].to_i }] }
        SELECT instance_type,
               COUNT(*) AS total,
               COUNT(*) FILTER (WHERE updated_at > created_at + interval '#{EDIT_DELAY}') AS edited
        FROM translations
        WHERE created_at >= #{connection.quote(from)} AND created_at < #{connection.quote(to)}
        GROUP BY instance_type
      SQL
    end

    # the languages of the users who signed in during the last 90 days (others: not supported by the app)
    def user_languages
      connection.select_all(<<~SQL).to_a.to_h { |row| [row['lang'], row['users'].to_i] }
        SELECT CASE WHEN COALESCE(NULLIF(lang, ''), 'fr') IN (#{supported}) THEN COALESCE(NULLIF(lang, ''), 'fr') ELSE 'other' END AS lang,
               COUNT(*) AS users
        FROM users
        WHERE deleted = false AND last_sign_in_at >= #{connection.quote(@now - 90.days)}
        GROUP BY 1
        ORDER BY 2 DESC
      SQL
    end

    # What we would send, according to what we agree to translate. The average over the months, because the
    # free tier is monthly.
    def scenarios months
      groups = ->(line) { line.source != PRIVATE_SOURCE }
      user_texts = ->(line) { !%w[auto status_update broadcast].include?(line.kind) }

      definitions = {
        'tout ce qui est traduit aujourd’hui (conversations privées vers toutes les langues)' => ->(month) { month.lines.sum(&:billed) },
        'sans les conversations privées' => ->(month) { month.lines.select(&groups).sum(&:billed) },
        'conversations privées vers la langue des autres participants si elle diffère, un message = un envoi' => ->(month) {
          month.lines.select(&groups).sum(&:billed) + month.private_lines.sum(&:billed)
        },
        'idem, mais chaque diffusion (broadcast) traduite une fois par langue : CE QUE FAIT LE CODE' => ->(month) {
          month.lines.select(&groups).sum(&:billed) + month.private_lines.reject { |line| line.kind == 'broadcast' }.sum(&:billed) + month.broadcasts.billed
        },
        'idem, sans les Smalltalk' => ->(month) {
          month.lines.select(&groups).reject { |line| line.source == SMALLTALK_SOURCE }.sum(&:billed) +
            month.private_lines.reject { |line| line.kind == 'broadcast' }.sum(&:billed) + month.broadcasts.billed
        },
        'idem, sans messages automatiques (auto / status_update / broadcast) des groupes' => ->(month) {
          month.lines.select(&groups).select(&user_texts).sum(&:billed) +
            month.private_lines.reject { |line| line.kind == 'broadcast' }.sum(&:billed) + month.broadcasts.billed
        }
      }

      definitions.to_h do |name, billed_in|
        billed = months.map(&billed_in)

        [name, {
          monthly_billed: billed,
          average_monthly_billed: billed.sum / [billed.size, 1].max,
          average_monthly_cost: billed.sum { |characters| self.class.cost(characters) } / [billed.size, 1].max
        }]
      end
    end
  end
end
