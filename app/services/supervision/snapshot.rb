module Supervision
  # The analyses of the supervision pages, computed in the background and kept in Redis: opening a
  # page never runs one.
  #
  # Before, every page computed its analysis while it was opened, and the synthesis computed all of
  # them in turn. On the production database their sum is longer than the request timeout
  # (Rack::Timeout, 5 s): the synthesis failed every time, and failed before its result could be
  # stored, so the next visit started again. Now each analysis is computed:
  #
  # - by the scheduled task (rake supervision:refresh_overview, hourly), when it is due (CADENCES);
  # - by SupervisionRefreshJob (Sidekiq), when a page is opened while its snapshot is missing or
  #   due, or when "Recalculer" is clicked. The page shows what it has at once, and reloads itself
  #   until the job has written the new snapshot.
  #
  # Each analysis keeps its own statement timeout (Guard), the page shows when it was computed and
  # how long it took. A computation that fails keeps the previous result (with its date) and says
  # why it failed. One that succeeds also writes its indicators of the day into History, which
  # shows how they evolve from day to day.
  class Snapshot
    KEY = 'supervision:snapshot:v1:%s'.freeze
    PENDING_KEY = 'supervision:snapshot:pending:v1:%s'.freeze
    # kept that long whatever its age: an old snapshot, shown with its date, beats an empty page
    TTL = 7.days
    # a computation is asked for once in this time at most (past it, the job is deemed lost)
    PENDING_TTL = 10.minutes
    # a computation asked for longer than this has not been run: are the workers running?
    PENDING_LATE = 2.minutes

    # due: recomputed by the scheduled task (and by the opening of the page) once its last attempt
    # is that old. stale: the snapshot is too old to be trusted, the scheduled task does not run.
    CADENCES = {
      # what is read "now": a stuck queue, a failing provider, a lock, a long query
      hourly: { label: 'toutes les heures', due: ->(at, now) { at < now - 50.minutes }, stale: ->(at, now) { at < now - 3.hours } },
      # what is about whole days: computed once a day, at the first run after midnight
      daily: { label: 'une fois par jour', due: ->(at, now) { at.to_date < now.to_date }, stale: ->(at, now) { at < now - 26.hours } }
    }.freeze

    # key => [the dashboard, its cadence]. The response times (Redis only) and the emails (their own
    # daily snapshot) are not computed here.
    DASHBOARDS = {
      sms: [SmsDashboard, :hourly],
      push: [PushDashboard, :hourly],
      openai: [OpenaiDashboard, :hourly],
      translations: [TranslationsDashboard, :hourly],
      salesforce: [SalesforceDashboard, :hourly],
      activity: [ActivityDashboard, :daily],
      database: [DatabaseDashboard, :hourly]
    }.freeze

    # result: the last analysis that succeeded (nil: none), computed_at and ms: its time and duration;
    # failed_at and error: the last attempt, when it failed; pending_since: a computation is asked for.
    Entry = Struct.new(:key, :result, :computed_at, :ms, :failed_at, :error, :pending_since, keyword_init: true) do
      def cadence
        Snapshot::CADENCES.fetch(Snapshot::DASHBOARDS.fetch(key).last)
      end

      # the last attempt failed (the result, if any, is older)
      def failed?
        failed_at.present? && (computed_at.nil? || failed_at > computed_at)
      end

      # time to compute again: never computed, or last attempt (success or failure) too old
      def due?(now = Time.zone.now)
        attempt = [computed_at, failed_at].compact.max
        attempt.nil? || cadence[:due].call(attempt, now)
      end

      def stale?(now = Time.zone.now)
        computed_at.present? && cadence[:stale].call(computed_at, now)
      end

      def pending?
        pending_since.present?
      end

      def late?(now = Time.zone.now)
        pending? && pending_since < now - PENDING_LATE
      end
    end

    class << self
      def keys
        DASHBOARDS.keys
      end

      # What is stored for +key+ (an Entry without result when there is nothing, or nothing readable).
      def read(key)
        key = key.to_sym
        raw, pending = $redis.mget(format(KEY, key), format(PENDING_KEY, key))
        # written by .compute only, in the Redis that already holds the Sidekiq jobs (as Rails.cache does)
        data = raw ? Marshal.load(raw) : {} # rubocop:disable Security/MarshalLoad

        Entry.new(key: key, **data.slice(:result, :computed_at, :ms, :failed_at, :error), pending_since: pending && Time.zone.at(pending.to_i))
      rescue Redis::BaseError => e
        Rails.logger.warn "type=supervision_snapshot.read_failed source=#{key} error=#{e.class}"
        Entry.new(key: key)
      rescue TypeError, ArgumentError, NameError => e
        # written by another version of the code (a Result whose members changed): as if missing
        Rails.logger.warn "type=supervision_snapshot.unreadable source=#{key} error=#{e.class}"
        Entry.new(key: key, pending_since: pending && Time.zone.at(pending.to_i))
      end

      # What a page shows: the stored entry, after asking for a computation when it is missing or due.
      def fetch(key, now: Time.zone.now)
        entry = read(key)
        return entry if entry.pending? || !entry.due?(now)

        request(key) ? read(key) : entry
      end

      # Asks SupervisionRefreshJob to compute +key+, unless it is already asked for. true when asked.
      def request(key)
        key = key.to_sym
        raise ArgumentError, "unknown supervision source #{key}" unless DASHBOARDS.key?(key)
        return false unless $redis.set(format(PENDING_KEY, key), Time.zone.now.to_i, nx: true, ex: PENDING_TTL.to_i)

        SupervisionRefreshJob.perform_async(key.to_s)
        true
      rescue Redis::BaseError => e
        Rails.logger.warn "type=supervision_snapshot.request_failed source=#{key} error=#{e.class}"
        false
      end

      # Runs the analysis of +key+ now and stores it (or its failure). Never raises.
      def compute(key, now: Time.zone.now)
        key = key.to_sym
        dashboard = DASHBOARDS.fetch(key).first
        previous = read(key)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        data =
          begin
            result = dashboard.call
            { result: result, computed_at: now, ms: elapsed_ms(started) }.tap { History.record(key, result, now: now) }
          rescue StandardError => e
            Rails.logger.warn "type=supervision_snapshot.compute_failed source=#{key} error=#{e.class}"
            previous.to_h.slice(:result, :computed_at, :ms).merge(failed_at: now, error: e.is_a?(Supervision::Error) ? e.message : "analyse impossible (#{e.class})")
          end

        write(key, data)
        Entry.new(key: key, **data)
      ensure
        clear_pending(key)
      end

      # Computes, one after the other, the analyses that are due (all of them with force: true),
      # and yields each entry with the duration of the attempt.
      def refresh_due(now: Time.zone.now, force: false)
        keys.filter_map do |key|
          next unless force || read(key).due?(now)

          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          compute(key, now: now).tap { |entry| yield entry, elapsed_ms(started) if block_given? }
        end
      end

      private

      def write(key, data)
        $redis.set(format(KEY, key), Marshal.dump(data), ex: TTL.to_i)
      rescue Redis::BaseError, TypeError => e
        Rails.logger.warn "type=supervision_snapshot.write_failed source=#{key} error=#{e.class}"
      end

      def clear_pending(key)
        $redis.del(format(PENDING_KEY, key))
      rescue Redis::BaseError
        nil # expires by itself
      end

      def elapsed_ms(started)
        ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
      end
    end
  end
end
