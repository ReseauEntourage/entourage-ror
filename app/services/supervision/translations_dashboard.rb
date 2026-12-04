module Supervision
  # Do the automatic translations (chat messages, actions, outings, neighborhoods) still
  # work? For the super admin supervision pages (Admin::SupervisionController#translations).
  #
  # The translation service is a scraped web page (Translatable.fetch_translation), and
  # any failure there is swallowed: the translation is stored as "" (or as bare html
  # tags) and nothing else happens, so neither Sentry nor the Sidekiq retries ever see
  # it. This page reads the result instead:
  #   - the SAMPLE most recent translations, language by language (same rule as the
  #     app: Translation.text_presence);
  #   - the recent chat messages that have no translation at all (job lost, queue
  #     stuck, translations disabled);
  #   - the queue of TranslatorJob;
  #   - a live test of the service, on demand (probe).
  #
  # Everything goes through the primary key or the existing indexes
  # (translations: instance_id/instance_type, chat_messages: created_at), on bounded samples.
  class TranslationsDashboard
    SAMPLE = 300
    # the state is computed on the most recent translations only
    STATE_SAMPLE = 50
    MESSAGES_SAMPLE = 1_000
    # a message younger than this may not be translated yet
    GRACE = 10.minutes
    QUEUE = 'translation'.freeze
    QUEUE_LATENCY_LIMIT = 30.minutes
    PROBE_TEXT = 'Bonjour'.freeze

    Language = Struct.new(:lang, :expected, :translated, keyword_init: true) do
      def rate
        expected.zero? ? nil : (translated * 100.0 / expected).round
      end
    end
    Day = Struct.new(:date, :total, :failed, :partial, keyword_init: true)
    Missing = Struct.new(:total, :missing, keyword_init: true)
    QueueStatus = Struct.new(:size, :latency, keyword_init: true)
    Probe = Struct.new(:state, :message, :translated, keyword_init: true)
    Result = Struct.new(
      :state, :sample_size, :sampled_since, :languages, :days, :messages, :queue,
      :disabled_on_write, :disabled_on_read, :last_complete_at, :notes,
      :recent_total, :recent_failed, :recent_incomplete, keyword_init: true
    )

    def self.call(now: Time.zone.now)
      new(now).call
    end

    # A live test of the translation service. Not part of #call: it is an outgoing request.
    def self.probe
      response = Translatable.fetch_translation(PROBE_TEXT, :fr, :en)
      body = response.body.to_s
      translated = Nokogiri::HTML(body, nil, 'UTF-8').css('.result-container').text.presence

      if response.code == '200' && translated
        Probe.new(state: :ok, message: 'Le service répond et traduit.', translated: translated)
      elsif body.match?(/captcha|unusual traffic|trafic inhabituel|sorry/i) || response.code == '429'
        Probe.new(state: :error, message: "Le service demande une vérification (captcha) ou limite les requêtes : HTTP #{response.code}.")
      elsif response.code == '200'
        Probe.new(state: :error, message: 'Le service répond mais la page ne contient plus de traduction (format modifié ?).')
      else
        Probe.new(state: :error, message: "Le service refuse la requête : HTTP #{response.code}.")
      end
    rescue StandardError => e
      Probe.new(state: :error, message: "Le service est injoignable : #{e.class}.")
    end

    def initialize(now)
      @now = now
    end

    def call
      Guard.call do
        rows = Translation.order(id: :desc).limit(SAMPLE).to_a.map { |translation| analyse(translation) }
        missing = missing_messages
        queue = queue_status

        Result.new(
          state: state(rows, missing, queue),
          sample_size: rows.size,
          sampled_since: rows.last&.fetch(:at),
          languages: languages(rows),
          days: days(rows),
          messages: missing,
          queue: queue,
          disabled_on_write: Translation.disable_on_write?,
          disabled_on_read: Translation.disable_on_read?,
          last_complete_at: rows.find { |row| row[:status] == :complete }&.fetch(:at),
          notes: [],
          # the translations the state is judged on: empty, and empty or partial
          recent_total: recent(rows).size,
          recent_failed: recent(rows).count { |row| row[:status] == :failed },
          recent_incomplete: recent(rows).count { |row| row[:status] != :complete }
        )
      end
    end

    private

    # { status: :complete | :partial | :failed | :nothing, expected: {lang => n}, translated: {lang => n}, at: }
    def analyse(translation)
      source = translation.from_lang.to_s
      fields = (translation[source] || {}).select { |_, value| Translation.text_presence(value) }.keys
      targets = Translation::LANGUAGES.map(&:to_s) - [source]

      translated = targets.to_h do |lang|
        [lang, fields.count { |field| Translation.text_presence((translation[lang] || {})[field]) }]
      end

      status =
        if fields.empty? then :nothing
        elsif translated.values.all?(fields.size) then :complete
        elsif translated.values.all?(&:zero?) then :failed
        else :partial
        end

      { status: status, expected: targets.to_h { |lang| [lang, fields.size] }, translated: translated, at: translation.updated_at }
    end

    def languages(rows)
      Translation::LANGUAGES.map do |lang|
        lang = lang.to_s
        considered = rows.select { |row| row[:expected].key?(lang) }

        Language.new(lang: lang, expected: considered.sum { |row| row[:expected][lang] }, translated: considered.sum { |row| row[:translated][lang] })
      end
    end

    def days(rows)
      rows.reject { |row| row[:status] == :nothing }.group_by { |row| row[:at].to_date }.map do |date, day_rows|
        Day.new(date: date, total: day_rows.size, failed: day_rows.count { |row| row[:status] == :failed }, partial: day_rows.count { |row| row[:status] == :partial })
      end.sort_by(&:date).reverse
    end

    # recent chat messages with a content and no translation row at all
    def missing_messages
      ids = ChatMessage.unscoped
        .where(created_at: (@now - 24.hours)..(@now - GRACE))
        .where.not(content: [nil, ''])
        .order(id: :desc).limit(MESSAGES_SAMPLE).pluck(:id)
      translated = Translation.where(instance_type: 'ChatMessage', instance_id: ids).pluck(:instance_id)

      Missing.new(total: ids.size, missing: (ids - translated).size)
    end

    def queue_status
      sidekiq_queue = Sidekiq::Queue.new(QUEUE)

      QueueStatus.new(size: sidekiq_queue.size, latency: sidekiq_queue.latency)
    rescue StandardError
      nil # Redis unreachable: the queue is simply not shown
    end

    def recent(rows)
      rows.reject { |row| row[:status] == :nothing }.first(STATE_SAMPLE)
    end

    # :error when half of the latest translations or more are empty, :warning when
    # some are empty or missing or when the queue is late, :idle when disabled
    def state(rows, messages, queue)
      return :idle if Translation.disable_on_write?

      recent = recent(rows)
      return :warning if recent.empty?

      failed = recent.count { |row| row[:status] == :failed }
      return :error if failed * 2 >= recent.size
      return :error if messages.total >= 5 && messages.missing * 2 >= messages.total

      incomplete = recent.count { |row| row[:status] != :complete }
      late = queue && queue.latency > QUEUE_LATENCY_LIMIT

      incomplete.zero? && messages.missing.zero? && !late ? :ok : :warning
    end
  end
end
