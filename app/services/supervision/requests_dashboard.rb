module Supervision
  # Response times of the API and of the back-office over the last 24 hours, and the
  # slowest endpoints, read from the counters of RequestTimings (Redis, no database
  # query). For the super admin supervision pages (Admin::SupervisionController#requests).
  #
  # Percentiles are upper bounds (see RequestTimings): "p95 <= 300 ms" means that 95 %
  # of the requests took at most 300 ms.
  class RequestsDashboard
    HOURS = 24
    ENDPOINT_DAYS = 2
    TOP = 15
    # an endpoint called less than this is not ranked
    MIN_REQUESTS = 20
    # Rack::Timeout stops requests at 5 s in production
    P95_WARNING = 2_000
    P95_ERROR = 5_000
    ERRORS_WARNING = 1.0
    ERRORS_ERROR = 5.0
    STATE_KINDS = %w(api admin).freeze

    Summary = Struct.new(:kind, :stats, :state, keyword_init: true)
    Endpoint = Struct.new(:kind, :name, :stats, keyword_init: true)
    Result = Struct.new(:state, :summaries, :hours, :slowest, :busiest, :enabled, keyword_init: true)

    RANK = { idle: 0, ok: 1, warning: 2, error: 3 }.freeze

    def self.call(now: Time.zone.now, kind: nil)
      new(now, kind).call
    end

    def initialize(now, kind)
      @now = now
      @kind = kind if RequestTimings::KINDS.include?(kind)
    end

    def call
      hours = RequestTimings.hourly(hours: HOURS, now: @now)
      summaries = RequestTimings::KINDS.map { |kind| summary(kind, hours) }
      endpoints = endpoints(RequestTimings.endpoints(days: ENDPOINT_DAYS, now: @now))

      Result.new(
        state: summaries.select { |s| STATE_KINDS.include?(s.kind) }.map(&:state).max_by { |state| RANK.fetch(state) } || :idle,
        summaries: summaries,
        hours: hours,
        slowest: endpoints.sort_by { |e| [-(e.stats.percentile(0.95) || 0), -e.stats.requests] }.first(TOP),
        busiest: endpoints.sort_by { |e| -e.stats.total_ms }.first(TOP),
        enabled: RequestTimings.enabled?
      )
    end

    private

    def summary(kind, hours)
      stats = hours.each_with_object(RequestTimings::Stats.empty) do |(_, by_kind), total|
        total.add(by_kind[kind]) if by_kind[kind]
      end

      Summary.new(kind: kind, stats: stats, state: state(stats))
    end

    def state(stats)
      return :idle if stats.requests.zero?

      p95 = stats.percentile(0.95)
      return :error if p95 >= P95_ERROR || stats.error_rate >= ERRORS_ERROR
      return :warning if p95 >= P95_WARNING || stats.error_rate >= ERRORS_WARNING

      :ok
    end

    def endpoints(all)
      all.select { |(kind, _), stats| stats.requests >= MIN_REQUESTS && (@kind.nil? || kind == @kind) }
        .map { |(kind, name), stats| Endpoint.new(kind: kind, name: name, stats: stats) }
    end
  end
end
