module Supervision
  # How the indicators of the supervision pages evolve, day by day and hour by hour.
  #
  # An analysis (Snapshot) tells the state "now": the share of the reads served from memory, the
  # failed pushes, what Salesforce still misses... History keeps one number per indicator and per day
  # (Paris time) in supervision_measures, so that each page can compare a day with the previous ones,
  # and one per hour in supervision_hourly_measures for the indicators that mean something hour by hour
  # (Metric#period). It is written:
  #
  # - by Snapshot.compute, after each analysis that succeeded (hourly, daily for the activity);
  # - by the scheduled task for the response times (Redis counters, not an analysis of Snapshot);
  # - by MailjetDashboardService for the emails (their own daily snapshot).
  #
  # What is kept for a day (or an hour) depends on the indicator, and its label says it:
  #
  # - about a whole day (SMS sent, sign-ups, requests): the count of that day; today's still grows;
  # - about a window that ends now (24 h, 7 days, the last translations) or a state (what Salesforce
  #   still misses, the size of the database): the value of the last computation of the day;
  # - a peak (a queue, the connections): the highest value of the computations of the day (:max);
  # - from a counter of PostgreSQL, cumulative since its last reset: the difference with the last
  #   computation of the day before, so what happened in about one day. Nothing when the day before
  #   has no measure, or when the statistics were reset in between.
  #
  # Per hour, only the states, the peaks, the PostgreSQL counters and the response times: an indicator
  # over a window of 24 hours or more would only be a moving average, and the activity is counted by
  # day. An hour holds the last computation made in it (or the highest, for a peak); the computations
  # are not exactly on the hour (opening a page or "Recalculer" adds some, an hour can stay empty). A
  # counter is compared with the last computation of an earlier hour made at least REFERENCE_MIN before.
  #
  # Recording never raises: a history that can not be written must not lose the analysis. No personal
  # data: counts, rates and durations only. The days are kept (about 60 rows a day), the hours
  # HOURLY_RETENTION (about 600 rows a day, deleted by .purge, called by the scheduled task).
  class History
    # shown on a page: the daily sparkline covers DAYS days, its table the COLUMNS most recent ones; the
    # hourly view covers HOURS hours
    DAYS = 30
    COLUMNS = 14
    HOURS = 72
    HOURLY_RETENTION = 30.days
    # an hourly counter is compared with a computation made between these two durations before
    REFERENCE_MIN = 20.minutes
    REFERENCE_MAX = 3.hours

    # aggregate: :last (the last value of the day or hour overwrites the previous ones) or :max (the
    # highest is kept). period: :day, :hour or :both. hidden: recorded only to compute other
    # indicators (the cumulative counters).
    Metric = Struct.new(:key, :label, :unit, :aggregate, :period, :hidden, keyword_init: true) do
      def in?(period)
        self.period == :both || self.period == period
      end
    end
    # measures: { Date or Time (start of the hour) => Float }
    Series = Struct.new(:metric, :measures, keyword_init: true) do
      delegate :key, :label, :unit, to: :metric

      def latest_at
        measures.keys.max
      end

      def latest
        measures[latest_at]
      end
    end
    # granularity: :day or :hour; periods: days or hours, the most recent first; since: the first period
    # with a measure (nil: none in the window)
    Table = Struct.new(:source, :granularity, :series, :periods, :since, keyword_init: true) do
      def empty?
        series.all? { |serie| serie.measures.empty? }
      end

      def hourly?
        granularity == :hour
      end
    end

    def self.metric(key, label, unit = :count, aggregate: :last, period: :day, hidden: false)
      Metric.new(key: key, label: label, unit: unit, aggregate: aggregate, period: period, hidden: hidden).freeze
    end
    private_class_method :metric

    # cumulative counters of PostgreSQL, compared from one day (or hour) to the next
    DATABASE_COUNTERS = %i(table_hit_blocks table_read_blocks index_hit_blocks index_read_blocks xact_commit deadlocks temp_files).freeze

    METRICS = {
      emails: [
        metric(:failing, 'Campagnes dont le dernier envoi a des échecs'),
        metric(:silent, 'Campagnes silencieuses')
      ],
      sms: [
        metric(:sent, 'SMS envoyés dans la journée'),
        metric(:failed, 'SMS en échec dans la journée'),
        metric(:failure_rate, 'Part des SMS en échec', :percent)
      ],
      push: [
        metric(:sent, 'Notifications (24 h)'),
        metric(:failure_rate, 'Échecs hors appareil (24 h)', :percent),
        metric(:ios_failure_rate, 'Échecs hors appareil, iOS (24 h)', :percent),
        metric(:android_failure_rate, 'Échecs hors appareil, Android (24 h)', :percent),
        metric(:recipient_failure_rate, "Échecs dus à l'appareil (24 h)", :percent),
        metric(:queue, "File d'attente (pic des relevés)", aggregate: :max, period: :both)
      ],
      openai: [
        metric(:requests, 'Requêtes (7 jours)'),
        metric(:failure_rate, 'Part en échec ou bloquées (7 jours)', :percent)
      ],
      translations: [
        metric(:failed_rate, "Traductions vides (parmi les #{TranslationsDashboard::STATE_SAMPLE} dernières)", :percent),
        metric(:incomplete_rate, "Traductions vides ou partielles (parmi les #{TranslationsDashboard::STATE_SAMPLE} dernières)", :percent),
        metric(:missing_rate, 'Messages sans traduction (24 h)', :percent),
        metric(:queue, "File d'attente (pic des relevés)", aggregate: :max, period: :both),
        metric(:latency, 'Attente dans la file (pic des relevés)', :seconds, aggregate: :max, period: :both)
      ],
      salesforce: [
        metric(:pending, 'Enregistrements non synchronisés', period: :both),
        metric(:failed_24h, 'Échecs dans les 24 h')
      ],
      activity: [
        metric(:signups, 'Inscriptions'),
        metric(:messages, 'Messages envoyés'),
        metric(:actions, 'Actions créées'),
        metric(:outings, 'Événements créés')
      ],
      requests: [
        metric(:api_requests, "Requêtes de l'API", period: :both),
        metric(:api_mean, "Temps moyen de l'API", :ms, period: :both),
        metric(:api_p95, "p95 de l'API (borne haute)", :ms, period: :both),
        metric(:api_errors, "Erreurs 5xx de l'API", :percent, period: :both),
        metric(:admin_requests, 'Requêtes du back-office', period: :both),
        metric(:admin_mean, 'Temps moyen du back-office', :ms, period: :both),
        metric(:admin_p95, 'p95 du back-office (borne haute)', :ms, period: :both),
        metric(:admin_errors, 'Erreurs 5xx du back-office', :percent, period: :both)
      ],
      database: [
        metric(:table_cache_day, 'Cache des tables, sur la journée', :percent),
        metric(:index_cache_day, 'Cache des index, sur la journée', :percent),
        metric(:table_cache_hour, "Cache des tables, sur l'heure", :percent, period: :hour),
        metric(:index_cache_hour, "Cache des index, sur l'heure", :percent, period: :hour),
        metric(:table_cache, 'Cache des tables, cumulé depuis la remise à zéro', :percent),
        metric(:index_cache, 'Cache des index, cumulé depuis la remise à zéro', :percent),
        metric(:connections, 'Connexions (pic des relevés)', aggregate: :max, period: :both),
        metric(:transactions_day, 'Transactions validées dans la journée'),
        metric(:transactions_hour, 'Transactions validées par heure', period: :hour),
        metric(:deadlocks_day, 'Interblocages dans la journée'),
        metric(:deadlocks_hour, 'Interblocages depuis le relevé précédent', period: :hour),
        metric(:temp_files_day, 'Fichiers temporaires dans la journée'),
        metric(:temp_files_hour, 'Fichiers temporaires depuis le relevé précédent', period: :hour),
        metric(:size, 'Taille de la base', :bytes),
        metric(:xid_age, 'Âge des transactions (blocage à 2 milliards)'),
        *DATABASE_COUNTERS.map { |key| metric(key, key.to_s, period: :both, hidden: true) },
        metric(:stats_reset, 'remise à zéro des statistiques (epoch)', period: :both, hidden: true)
      ]
    }.freeze

    class << self
      def sources
        METRICS.keys
      end

      # Does +source+ have indicators shown hour by hour?
      def hourly?(source)
        METRICS.fetch(source.to_sym, []).any? { |metric| !metric.hidden && metric.in?(:hour) }
      end

      # Records the indicators of +result+ (what the analysis of +source+ returned; for :requests, the
      # hourly counters of RequestTimings). Returns the number of values written, nil when it failed.
      def record(source, result, now: Time.zone.now)
        new(source, now).record(result)
      rescue StandardError => e
        record_failed(source, e)
      end

      # The response times are not an analysis of Snapshot (their page reads Redis when it is opened): the
      # scheduled task records yesterday and today, and the last 48 hours one by one, from the hourly
      # counters, kept 3 days.
      def record_requests(now: Time.zone.now)
        record(:requests, RequestTimings.hourly(hours: 48, now: now), now: now)
      rescue StandardError => e
        record_failed(:requests, e)
      end

      # Deletes the hours older than HOURLY_RETENTION. Returns the number of rows deleted, nil when it failed.
      def purge(now: Time.zone.now)
        SupervisionHourlyMeasure.where('hour < ?', now - HOURLY_RETENTION).delete_all
      rescue StandardError => e
        Rails.logger.warn "type=supervision_history.purge_failed error=#{e.class}"
        nil
      end

      # The evolution of the indicators of +source+, by day over the last DAYS days or by hour over the
      # last HOURS hours (+by+: :day or :hour), the current one included, or nil when it can not be read.
      def for(source, by: :day, now: Time.zone.now)
        source = source.to_sym
        by = :day unless by == :hour && hourly?(source)
        metrics = METRICS.fetch(source).reject(&:hidden).select { |metric| metric.in?(by) }
        periods = by == :hour ? (0...HOURS).map { |ago| now.beginning_of_hour - ago.hours } : (0...DAYS).map { |ago| now.to_date - ago }
        model, column = by == :hour ? [SupervisionHourlyMeasure, :hour] : [SupervisionMeasure, :day]

        rows = model.where(source: source.to_s, metric: metrics.map { |metric| metric.key.to_s }, column => periods.last..periods.first)
          .pluck(:metric, column, :value)
        rows.each { |row| row[1] = row[1].in_time_zone } if by == :hour
        by_metric = rows.group_by(&:first)

        Table.new(
          source: source, granularity: by, periods: periods, since: rows.map(&:second).min,
          series: metrics.map { |metric| Series.new(metric: metric, measures: (by_metric[metric.key.to_s] || []).to_h { |_, period, value| [period, value] }) }
        )
      rescue ActiveRecord::ActiveRecordError => e
        Rails.logger.warn "type=supervision_history.read_failed source=#{source} error=#{e.class}"
        nil
      end

      private

      def record_failed(source, error)
        Rails.logger.warn "type=supervision_history.record_failed source=#{source} error=#{error.class}"
        nil
      end
    end

    def initialize(source, now)
      @source = source.to_sym
      @now = now
      @today = now.to_date
      @hour = now.beginning_of_hour
      @metrics = METRICS.fetch(@source).index_by(&:key)
    end

    def record(result)
      days = clean(send(:"#{@source}_values", result), :day)
      hours = clean(hourly_values(result, days), :hour)

      write(SupervisionMeasure, :day, days)
      write(SupervisionHourlyMeasure, :hour, hours)
      days.size + hours.size
    end

    private

    # the values of +period+ that can be stored: of an indicator of that period, a finite number, one
    # per period and indicator (the last one)
    def clean(values, period)
      values
        .select { |_, key, value| @metrics[key]&.in?(period) && value.present? && value.to_f.finite? }
        .index_by { |at, key, _| [at, key] }.values
    end

    def write(model, column, values)
      rows = values.map { |at, key, value| { source: @source.to_s, metric: key.to_s, column => at, value: value.to_f, measured_at: @now } }
      peaks, lasts = rows.partition { |row| @metrics.fetch(row[:metric].to_sym).aggregate == :max }
      unique_by = [:source, :metric, column]

      model.upsert_all(lasts, unique_by: unique_by) if lasts.any?
      return if peaks.empty?

      model.upsert_all(
        peaks, unique_by: unique_by,
        on_duplicate: Arel.sql("value = GREATEST(#{model.table_name}.value, EXCLUDED.value), measured_at = EXCLUDED.measured_at")
      )
    end

    # By default, the indicators of both periods (states and peaks) take in the current hour the value
    # they took today. The others have their own <source>_hourly_values.
    def hourly_values(result, days)
      method = :"#{@source}_hourly_values"
      return send(method, result) if respond_to?(method, true)

      days.filter_map { |day, key, value| [@hour, key, value] if day == @today }
    end

    # values of the day (today), for the indicators read "now"
    def today(pairs)
      pairs.map { |key, value| [@today, key, value] }
    end

    def rate(part, total)
      total.to_f.zero? ? nil : part * 100.0 / total
    end

    def emails_values(result)
      rows = result.rows.reject(&:unregistered)

      today(failing: rows.count { |row| row.failure_state != :ok }, silent: rows.count(&:silent))
    end

    # whole days: the first day of the window is cut (it started before the window), today still grows
    def sms_values(result)
      first = (@now - SmsDashboard::DAYS.days).to_date + 1
      by_day = result.days.index_by(&:date)

      (first..@today).flat_map do |day|
        sent = by_day[day]&.total.to_i
        failed = by_day[day]&.failed.to_i

        [[day, :sent, sent], [day, :failed, failed], [day, :failure_rate, rate(failed, sent)]]
      end
    end

    def push_values(result)
      attempts = ->(lines) { lines.sum { |line| line.delivered + line.recipient_failed + line.other_failed } }
      failure_rate = ->(lines) { rate(lines.sum(&:other_failed), attempts.call(lines)) }
      ios, android = %w(Rpush::Apnsp8::Notification Rpush::Fcm::Notification).map do |type|
        result.lines.select { |line| line.platform == PushDashboard.platform(type) }
      end

      today(
        sent: result.lines.sum(&:total),
        failure_rate: failure_rate.call(result.lines),
        ios_failure_rate: failure_rate.call(ios),
        android_failure_rate: failure_rate.call(android),
        recipient_failure_rate: rate(result.lines.sum(&:recipient_failed), attempts.call(result.lines)),
        queue: result.queue_size
      )
    end

    def openai_values(result)
      failed = result.lines.sum { |line| line.error + line.stuck }

      today(requests: result.lines.sum(&:total), failure_rate: rate(failed, failed + result.lines.sum(&:success)))
    end

    def translations_values(result)
      today(
        failed_rate: rate(result.recent_failed, result.recent_total),
        incomplete_rate: rate(result.recent_incomplete, result.recent_total),
        missing_rate: rate(result.messages.missing, result.messages.total),
        queue: result.queue&.size,
        latency: result.queue&.latency
      )
    end

    def salesforce_values(result)
      today(pending: result.total, failed_24h: result.last_24h)
    end

    # whole days only (the analysis runs after midnight and counts up to yesterday), zero included
    def activity_values(result)
      days = (result.yesterday - (ActivityDashboard::WEEKS * 7))..result.yesterday

      result.metrics.flat_map do |metric|
        days.map { |day| [day, metric.key, metric.counts.fetch(day, 0)] }
      end
    end

    # +hours+: RequestTimings.hourly over (at least) the last 48 hours, which hold yesterday whole
    def requests_values(hours)
      hours.group_by { |time, _| time.to_date }.select { |day, _| day >= @today - 1 }.flat_map do |day, day_hours|
        %w(api admin).flat_map { |kind| request_stats(day, kind, day_hours.filter_map { |_, by_kind| by_kind[kind] }) }
      end
    end

    # each hour of +hours+, the current one still growing
    def requests_hourly_values(hours)
      hours.flat_map do |time, by_kind|
        %w(api admin).flat_map { |kind| request_stats(time, kind, [by_kind[kind]].compact) }
      end
    end

    def request_stats(at, kind, stats)
      total = stats.each_with_object(RequestTimings::Stats.empty) { |one, sum| sum.add(one) }

      [
        [at, :"#{kind}_requests", total.requests],
        [at, :"#{kind}_mean", total.mean_ms],
        [at, :"#{kind}_p95", total.percentile(0.95)], # above the last bucket: infinite, not kept
        [at, :"#{kind}_errors", total.error_rate]
      ]
    end

    def database_values(result)
      measures = result.measures || {}
      counters = database_counters(measures)
      before = SupervisionMeasure.where(source: @source.to_s, day: @today - 1, metric: counters.keys.map(&:to_s)).pluck(:metric, :value).to_h.transform_keys(&:to_sym)
      delta = counter_deltas(counters, before)

      today(
        table_cache_day: hit_rate(delta[:table_hit_blocks], delta[:table_read_blocks]),
        index_cache_day: hit_rate(delta[:index_hit_blocks], delta[:index_read_blocks]),
        table_cache: hit_rate(measures[:table_hit_blocks], measures[:table_read_blocks]),
        index_cache: hit_rate(measures[:index_hit_blocks], measures[:index_read_blocks]),
        connections: measures[:connections],
        transactions_day: delta[:xact_commit],
        deadlocks_day: delta[:deadlocks],
        temp_files_day: delta[:temp_files],
        size: measures[:size_bytes],
        xid_age: measures[:xid_age],
        **counters
      )
    end

    # compared with the last computation of an earlier hour made between REFERENCE_MIN and REFERENCE_MAX
    # before: the hour just before, or the one before it when its computation is too recent
    def database_hourly_values(result)
      measures = result.measures || {}
      counters = database_counters(measures)
      earlier = SupervisionHourlyMeasure
        .where(source: @source.to_s, metric: counters.keys.map(&:to_s), hour: (@hour - REFERENCE_MAX)...@hour, measured_at: ..(@now - REFERENCE_MIN))
        .pluck(:hour, :metric, :value, :measured_at)
      reference = earlier.select { |hour, *| hour == earlier.map(&:first).max }
      before = reference.to_h { |_, metric, value, _| [metric.to_sym, value] }
      delta = counter_deltas(counters, before)
      hours = reference.any? ? (@now - reference.map(&:last).max) / 3600.0 : nil

      [
        [:table_cache_hour, hit_rate(delta[:table_hit_blocks], delta[:table_read_blocks])],
        [:index_cache_hour, hit_rate(delta[:index_hit_blocks], delta[:index_read_blocks])],
        [:connections, measures[:connections]],
        [:transactions_hour, delta[:xact_commit] && hours ? delta[:xact_commit] / hours : nil],
        [:deadlocks_hour, delta[:deadlocks]],
        [:temp_files_hour, delta[:temp_files]],
        *counters
      ].map { |key, value| [@hour, key, value] }
    end

    def database_counters(measures)
      measures.slice(*DATABASE_COUNTERS).merge(stats_reset: measures[:stats_reset].to_i) # never reset: 0
    end

    # what each counter grew by since +before+ (the counters of an earlier computation), nil when they are
    # not comparable: no earlier computation, or a reset of the statistics in between
    def counter_deltas(counters, before)
      comparable = before[:stats_reset].present? && before[:stats_reset].to_i == counters[:stats_reset]

      DATABASE_COUNTERS.index_with do |key|
        comparable && counters[key] && before[key] && counters[key] >= before[key] ? counters[key] - before[key] : nil
      end
    end

    def hit_rate(hit, read)
      hit && read ? rate(hit, hit + read) : nil
    end
  end
end
