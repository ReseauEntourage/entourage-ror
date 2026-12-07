module Supervision
  # How long the API and the back-office take to answer, measured in the application
  # itself: neither the database (pg_stat_statements knows queries, not requests) nor the
  # logs (the back-office has no log drain) can tell it.
  #
  # Every request is counted in Redis, in two sets of counters, both made of plain
  # integers (no URL, no parameter, no user: only "controller#action"):
  #   - hourly, per kind of request (api, admin, other): to see the evolution;
  #   - daily, per kind and endpoint: to find the slowest endpoints.
  # Durations are counted in buckets (EDGES), so percentiles are read as "at most X ms":
  # an upper bound within one bucket, not an exact value.
  #
  # Cost of a request: a few additions to a hash in memory, no network. The counts are
  # sent to Redis every FLUSH_INTERVAL seconds by a background thread with its own
  # connection and a short timeout: a slow or missing Redis never slows a request down
  # (the counts of the batch are lost, that is all). A dyno that stops loses at most
  # FLUSH_INTERVAL seconds of counts. DISABLE_REQUEST_TIMINGS=true switches it all off.
  # Memory in Redis: a few thousand fields per day (about 300 endpoints), kept
  # HOURLY_TTL / DAILY_TTL.
  module RequestTimings
    # upper bounds of the duration buckets, in ms; one more bucket above the last one
    EDGES = [5, 10, 20, 50, 100, 200, 300, 500, 750, 1_000, 1_500, 2_000, 3_000, 5_000, 10_000].freeze
    HOURLY_TTL = 3.days
    DAILY_TTL = 9.days
    KINDS = %w(api admin other).freeze
    IGNORED_CONTROLLERS = %w(Api::V1::UptimesController).freeze
    FLUSH_INTERVAL = 10 # seconds
    REDIS_TIMEOUT = 1 # seconds
    HOURLY_PREFIX = 'request_timings:h:'.freeze
    DAILY_PREFIX = 'request_timings:d:'.freeze

    Stats = Struct.new(:requests, :total_ms, :db_ms, :errors, :buckets, keyword_init: true) do
      def self.empty
        new(requests: 0, total_ms: 0, db_ms: 0, errors: 0, buckets: Array.new(EDGES.size + 1, 0))
      end

      def add(other)
        self.requests += other.requests
        self.total_ms += other.total_ms
        self.db_ms += other.db_ms
        self.errors += other.errors
        buckets.each_index { |i| buckets[i] += other.buckets[i] }
        self
      end

      def mean_ms
        requests.zero? ? nil : (total_ms.to_f / requests).round
      end

      def db_share
        total_ms.zero? ? nil : (db_ms * 100.0 / total_ms).round
      end

      def error_rate
        requests.zero? ? nil : errors * 100.0 / requests
      end

      # the upper bound of the bucket holding the +q+ quantile (0.95 => p95); nil above the last bucket
      def percentile(q)
        return if requests.zero?

        rank = (requests * q).ceil
        seen = 0
        buckets.each_with_index do |count, index|
          seen += count
          return (EDGES[index] || Float::INFINITY) if seen >= rank
        end
      end
    end

    @mutex = Mutex.new
    @buffer = Hash.new(0)

    module_function

    def enabled?
      ENV['DISABLE_REQUEST_TIMINGS'] != 'true'
    end

    def kind(controller)
      name = controller.to_s
      return 'api' if name.start_with?('Api::')
      return 'admin' if name.start_with?('Admin::', 'OrganizationAdmin::')

      'other'
    end

    def bucket(duration_ms)
      EDGES.index { |edge| duration_ms <= edge } || EDGES.size
    end

    def hour_key(time)
      "#{HOURLY_PREFIX}#{time.in_time_zone.strftime('%Y%m%d%H')}"
    end

    def day_key(time)
      "#{DAILY_PREFIX}#{time.in_time_zone.strftime('%Y%m%d')}"
    end

    # Never raises: measuring must not break a request. Only counts in memory.
    def record(controller:, action:, duration:, db: 0, status: nil, now: Time.zone.now)
      return unless enabled?
      return if IGNORED_CONTROLLERS.include?(controller.to_s)

      request_kind = kind(controller)
      ms = duration.to_f.round
      db_ms = db.to_f.round
      error = status.to_i >= 500 || status.nil?
      index = bucket(duration.to_f)

      [[hour_key(now), request_kind], [day_key(now), "#{request_kind}|#{controller}##{action}"]].each do |key, prefix|
        add(key, "#{prefix}|n", 1)
        add(key, "#{prefix}|ms", ms)
        add(key, "#{prefix}|db", db_ms)
        add(key, "#{prefix}|b#{index}", 1)
        add(key, "#{prefix}|e", 1) if error
      end

      start_flusher
    rescue StandardError => e
      Rails.logger.warn "type=request_timings.record_failed error=#{e.class}"
    end

    def add(key, field, count)
      mutex.synchronize { buffer[[key, field]] += count }
    end

    # Sends what was counted since the last flush to Redis, in one round trip. A failure
    # drops the batch (and is logged).
    def flush!
      batch = mutex.synchronize { buffer.dup.tap { buffer.clear } }
      return if batch.empty?

      redis = client
      redis.pipelined do |pipeline|
        batch.each { |(key, field), count| pipeline.hincrby(key, field, count) }
        batch.keys.map(&:first).uniq.each { |key| pipeline.expire(key, (key.start_with?(HOURLY_PREFIX) ? HOURLY_TTL : DAILY_TTL).to_i) }
      end
    rescue StandardError => e
      Rails.logger.warn "type=request_timings.flush_failed error=#{e.class}"
    end

    # a connection of its own: the shared one would make the requests wait for a slow Redis
    def client
      @client ||= Redis.new(
        url: ENV['HEROKU_REDIS_GOLD_URL'] || ENV['REDIS_URL'], ssl_params: { verify_mode: OpenSSL::SSL::VERIFY_NONE },
        timeout: REDIS_TIMEOUT, reconnect_attempts: 0
      )
    end

    def mutex
      @mutex
    end

    def buffer
      @buffer
    end

    # Started by the first request, and again after a fork (puma workers): threads do not survive it.
    def start_flusher
      return if Rails.env.test? # the specs call flush! themselves
      return if @flusher&.alive? && @flusher_pid == Process.pid

      mutex.synchronize do
        return if @flusher&.alive? && @flusher_pid == Process.pid

        @flusher_pid = Process.pid
        @client = nil
        buffer.clear
        @flusher = Thread.new do
          loop do
            sleep FLUSH_INTERVAL
            flush!
          end
        end
        at_exit { flush! if @flusher_pid == Process.pid }
      end
    end

    # { kind => Stats } for each of the last +hours+ hours, most recent first:
    # [[time, { 'api' => Stats, ... }], ...]
    def hourly(hours: 24, now: Time.zone.now)
      times = (0...hours).map { |ago| now.beginning_of_hour - ago.hours }
      hashes = $redis.pipelined { |pipeline| times.each { |time| pipeline.hgetall(hour_key(time)) } }

      times.zip(hashes).map { |time, hash| [time, parse(hash).transform_keys { |key| key.split('|').first }] }
    end

    # { [kind, "Controller#action"] => Stats } for the +days+ most recent days
    def endpoints(days: 2, now: Time.zone.now)
      hashes = $redis.pipelined { |pipeline| (0...days).each { |ago| pipeline.hgetall(day_key(now - ago.days)) } }

      hashes.each_with_object({}) do |hash, merged|
        parse(hash).each do |prefix, stats|
          kind, endpoint = prefix.split('|', 2)
          (merged[[kind, endpoint]] ||= Stats.empty).add(stats)
        end
      end
    end

    # "api|Api::V1::FooController#index|n" => 12 ... => { "api|Api::V1::FooController#index" => Stats }
    def parse(hash)
      hash.each_with_object({}) do |(field, value), stats|
        prefix, counter = field.rpartition('|').values_at(0, 2)
        entry = (stats[prefix] ||= Stats.empty)
        count = value.to_i

        case counter
        when 'n' then entry.requests = count
        when 'ms' then entry.total_ms = count
        when 'db' then entry.db_ms = count
        when 'e' then entry.errors = count
        when /\Ab(\d+)\z/ then entry.buckets[Regexp.last_match(1).to_i] = count if Regexp.last_match(1).to_i <= EDGES.size
        end
      end
    end

    def register!
      # called at each code reload in development: replace the previous subscription
      ActiveSupport::Notifications.unsubscribe($supervision_request_timings) if $supervision_request_timings

      $supervision_request_timings = ActiveSupport::Notifications.subscribe('process_action.action_controller') do |_name, start, finish, _id, payload|
        record(
          controller: payload[:controller], action: payload[:action], duration: (finish - start) * 1000,
          db: payload[:db_runtime] || 0, status: payload[:status]
        )
      end
    end
  end
end
