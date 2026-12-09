module Supervision
  # Do the OpenAI requests (matching of actions, offensive content detection) still
  # work? Read from openai_requests, for the super admin supervision pages
  # (Admin::SupervisionController#openai).
  #
  # One request is created per record (unique index on the instance) and processed by
  # OpenaiRequestJob, which never retries: a request that failed stays failed, and one
  # whose job died before the performer started (missing assistant configuration, for
  # example) stays without status forever, which is reported as "stuck". A matching request
  # is processed by the hourly semantic_matching:process_pending: it waits "pending", and is
  # stuck only when that task has not run for a while (updated_at: a request queued again
  # after an edit is not stuck at once).
  #
  # openai_requests has no index on created_at: the window is bounded by ids (IdWindow).
  # The last success is looked for backwards from the most recent request.
  class OpenaiDashboard
    DAYS = 7
    MAX_ROWS = 50_000
    # a request without result for longer than this is stuck
    STUCK_AFTER = 15.minutes
    # the matchings wait for the hourly run of semantic_matching:process_pending (MatchingServices::PendingProcessor):
    # stuck after two runs missed
    MATCHING_STUCK_AFTER = 150.minutes
    TOP_ERRORS = 10

    Line = Struct.new(
      :module_type, :state, :total, :success, :error, :stuck, :last_request_at, :last_success_at, :last_error_at,
      keyword_init: true
    )
    Error = Struct.new(:module_type, :message, :count, :last_at, keyword_init: true)
    Assistant = Struct.new(:module_type, :assistant_id, :api_key_present, :updated_at, keyword_init: true)
    Result = Struct.new(:state, :lines, :errors, :assistants, :analysed_rows, keyword_init: true)

    def self.call(now: Time.zone.now)
      new(now).call
    end

    def initialize(now)
      @now = now
    end

    def call
      Guard.call do
        window = IdWindow.since(OpenaiRequest, @now - DAYS.days, max_rows: MAX_ROWS)
        scope = window ? OpenaiRequest.where(id: window.range).where('created_at >= ?', @now - DAYS.days) : OpenaiRequest.none
        lines = window ? lines(scope) : []

        Result.new(
          state: lines.map(&:state).max_by { |state| RANK.fetch(state) } || :idle,
          lines: lines,
          errors: window ? errors(scope) : [],
          assistants: assistants,
          analysed_rows: window&.size.to_i
        )
      end
    end

    private

    RANK = { idle: 0, ok: 1, warning: 2, error: 3 }.freeze

    def lines(scope)
      stuck_before = @now - STUCK_AFTER
      matching_stuck_before = @now - MATCHING_STUCK_AFTER

      scope.group(:module_type).pluck(
        :module_type,
        Arel.sql('count(*)'),
        Arel.sql("count(*) FILTER (WHERE status = 'success')"),
        Arel.sql("count(*) FILTER (WHERE status = 'error')"),
        Arel.sql(ActiveRecord::Base.sanitize_sql_array(["count(*) FILTER (WHERE status IS DISTINCT FROM 'success' AND status IS DISTINCT FROM 'error' AND updated_at < (CASE WHEN module_type = 'matching' THEN ?::timestamp ELSE ?::timestamp END))", matching_stuck_before, stuck_before])),
        Arel.sql('max(created_at)'),
        Arel.sql("max(run_ends_at) FILTER (WHERE status = 'error')")
      ).map do |module_type, total, success, error, stuck, last_request_at, last_error_at|
        Line.new(
          module_type: module_type, state: state(success, error, stuck), total: total, success: success, error: error, stuck: stuck,
          last_request_at: last_request_at&.in_time_zone, last_success_at: last_success_at(module_type), last_error_at: last_error_at&.in_time_zone
        )
      end.sort_by { |line| [-RANK.fetch(line.state), line.module_type] }
    end

    # looked for backwards from the most recent request, whatever the window
    def last_success_at(module_type)
      OpenaiRequest.where(module_type: module_type, status: 'success').order(id: :desc).limit(1).pick(:run_ends_at)&.in_time_zone
    end

    # :error when nothing succeeded or half of the finished requests or more failed (or
    # are stuck), :warning when some did
    def state(success, error, stuck)
      failed = error + stuck

      return :ok if failed.zero?
      return :error if success.zero? || failed * 2 >= success + failed

      :warning
    end

    def errors(scope)
      scope.where(status: 'error')
        .group(:module_type, Arel.sql('left(error, 200)'))
        .order(Arel.sql('count(*) DESC'))
        .limit(TOP_ERRORS)
        .pluck(:module_type, Arel.sql('left(error, 200)'), Arel.sql('count(*)'), Arel.sql('max(run_ends_at)'))
        .map { |module_type, message, count, at| Error.new(module_type: module_type, message: message, count: count, last_at: at&.in_time_zone) }
    end

    # the keys are never read, only their presence
    def assistants
      OpenaiAssistant.order(:module_type).pluck(:module_type, :assistant_id, Arel.sql("api_key <> ''"), :updated_at).map do |module_type, assistant_id, api_key_present, updated_at|
        Assistant.new(module_type: module_type, assistant_id: assistant_id, api_key_present: api_key_present, updated_at: updated_at&.in_time_zone)
      end
    end
  end
end
