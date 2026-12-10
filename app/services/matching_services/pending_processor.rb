module MatchingServices
  # Computes the recommandations of the entraides that wait for it, in one go.
  #
  # Saving an entraide (creation, new title or description) only marks its openai_request as pending
  # (OpenaiRequest#run). This processor, run every hour by Heroku Scheduler (rake semantic_matching:process_pending),
  # empties that queue: it loads the local model once, then embeds and matches each entraide (Performer).
  # The recommandations of an entraide therefore come up to an hour after it was written, which the team accepts, and
  # the model costs memory only for the minutes the run lasts, in a one-off dyno, instead of a permanent worker.
  #
  # - Nothing pending, and no event, group, lieu or content to embed: the run ends before the model is fetched or
  #   loaded (the common case).
  # - Once the entraides are done, the catalogue that a need can be answered with (EmbeddingServices::Catalog) is
  #   embedded, with a time of its own: the entraides that wait come first, their latency is the one people see.
  # - Last, the alerts about a new content (ContentAlerts, SEMANTIC_ALERTS_MODE): in SQL, without the model, so
  #   they run even when nothing waits. A failure there never fails the run.
  # - One run at a time: a run that lasts more than an hour does not overlap the next one (advisory lock).
  # - A run stops starting entraides after MAX_RUNTIME, the rest waits for the next one.
  # - An entraide closed, deleted or older than 30 days since it was queued is not matched (and its vector is not
  #   kept: EmbeddingServices::Purge).
  # - An entraide edited while it was being matched is queued again.
  # - A model that cannot be loaded (bucket unreachable...) fails the whole run before any entraide is touched,
  #   and the requests stay pending: the next run tries again.
  class PendingProcessor
    LOCK_KEY = 7_204_911
    DEFAULT_LIMIT = 500
    DEFAULT_MAX_RUNTIME = 45.minutes
    # consecutive failures after which the run stops (database or model down): the next run tries again
    MAX_CONSECUTIVE_FAILURES = 10

    Result = Struct.new(:matched, :skipped, :failed, :requeued, :remaining, :already_running, :catalog_embedded, :catalog_remaining, :alerts, keyword_init: true) do
      def to_s
        return 'already running' if already_running

        text = "matched=#{matched} skipped=#{skipped} failed=#{failed} requeued=#{requeued} remaining=#{remaining}"
        text += " catalog_embedded=#{catalog_embedded} catalog_remaining=#{catalog_remaining}" unless catalog_embedded.nil?
        text += " alerts[#{alerts}]" if alerts.present?
        text
      end
    end

    def initialize limit: DEFAULT_LIMIT, max_runtime: DEFAULT_MAX_RUNTIME, catalog: EmbeddingServices::Catalog.new
      @limit = limit
      @max_runtime = max_runtime
      @catalog = catalog
    end

    def call
      with_lock do
        @result = Result.new(matched: 0, skipped: 0, failed: 0, requeued: 0, remaining: 0, already_running: false)
        ids = OpenaiRequest.pending_matching.order(:updated_at, :id).limit(@limit).pluck(:id)

        process(ids) if ids.any?
        embed_catalog
        run_alerts

        @result.remaining = OpenaiRequest.pending_matching.count
        @result
      end
    end

    private

    def process ids
      EmbeddingServices::Model.warm_up

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @max_runtime
      consecutive_failures = 0

      ids.each do |id|
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        break if consecutive_failures >= MAX_CONSECUTIVE_FAILURES

        outcome = process_one(id)
        consecutive_failures = outcome == :failed ? consecutive_failures + 1 : 0
      end
    end

    # Proposes the alerts about a new content, then sends the validated ones. Never fails the run.
    def run_alerts
      return unless ContentAlerts::Settings.active?

      proposed = ContentAlerts::Proposer.new.call
      sent = ContentAlerts::Sender.new.call unless proposed.dry_run

      @result.alerts = ["mode=#{ContentAlerts::Settings.mode}", "proposer(#{proposed})", sent && "sender(#{sent})"].compact.join(' ')
    rescue StandardError => e
      Sentry.capture_exception(e)
      Rails.logger.error("content_alerts.failed error=#{e.class}: #{e.message}")
      @result.alerts = "failed=#{e.class}"
    end

    # The model is loaded only when something is left to embed. Not before the matching is on: nothing reads these
    # vectors, and turning it on is preceded by semantic_matching:backfill_catalog.
    def embed_catalog
      return unless Policy.enabled?
      return unless @catalog.remaining.positive?

      EmbeddingServices::Model.warm_up
      catalog = @catalog.call

      @result.catalog_embedded = catalog.embedded
      @result.catalog_remaining = catalog.remaining
    end

    # @return [Symbol] :matched, :skipped, :failed or :ignored
    def process_one id
      openai_request = OpenaiRequest.pending_matching.find_by(id: id)
      return :ignored unless openai_request

      reason = unusable_reason(openai_request)
      return skip(openai_request, reason) if reason

      text = text_of(openai_request.fetch_instance)
      Performer.new(openai_request: openai_request).perform

      openai_request.reload
      requeue_if_edited(openai_request, text)

      outcome = openai_request.error? ? :failed : :matched
      @result[outcome] += 1
      outcome
    end

    def unusable_reason openai_request
      instance = openai_request.fetch_instance

      return 'Entraide closed' unless instance.status.to_s.in?(%w[open full])
      return 'Entraide older than 30 days' if instance.created_at < Policy::MAX_OFFER_AGE.ago
    rescue ActiveRecord::RecordNotFound
      'Entraide deleted'
    end

    # a success, as the runs that find nothing: the request is done, there is just nothing to match
    def skip openai_request, reason
      openai_request.update_columns(
        status: 'success', error: "Not matched: #{reason}", run_starts_at: Time.current, run_ends_at: Time.current, updated_at: Time.current
      )
      @result.skipped += 1
      :skipped
    end

    # the text can change while the run computes: the result is then outdated
    def requeue_if_edited openai_request, text
      return if text_of(openai_request.fetch_instance) == text

      openai_request.mark_pending
      @result.requeued += 1
    end

    def text_of instance
      EmbeddingServices::Text.for(instance.reload)
    end

    def with_lock
      connection = ActiveRecord::Base.connection

      unless connection.select_value("SELECT pg_try_advisory_lock(#{LOCK_KEY})")
        return Result.new(matched: 0, skipped: 0, failed: 0, requeued: 0, remaining: 0, already_running: true)
      end

      begin
        yield
      ensure
        connection.execute("SELECT pg_advisory_unlock(#{LOCK_KEY})")
      end
    end
  end
end
