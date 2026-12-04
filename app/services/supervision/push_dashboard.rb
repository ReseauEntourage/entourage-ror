module Supervision
  # Did the push notifications really leave? Read from rpush_notifications, for the
  # super admin supervision pages (Admin::SupervisionController#push).
  #
  # "Delivered" means accepted by APNs / FCM. Rpush runs embedded in the Sidekiq worker
  # (config/initializers/sidekiq.rb) and a failure to start it is only logged, so the
  # first thing to look at is the queue: notifications waiting for a long time mean
  # that nothing delivers them.
  #
  # rpush_notifications is big and its only index is partial (not delivered and not
  # failed). The queue is read through that index (the WHERE clause below must keep
  # the same two conditions), the rest by a window of ids (see IdWindow), WINDOW hours
  # and MAX_ROWS rows at most.
  class PushDashboard
    WINDOW = 24.hours
    MAX_ROWS = 100_000
    # a notification waiting for longer than this is stuck
    STUCK_AFTER = 15.minutes
    # the queue size is not counted beyond
    QUEUE_CAP = 10_000
    TOP_ERRORS = 10

    # the device is gone or the token is wrong: says nothing about the platform
    RECIPIENT_ERROR = /BadDeviceToken|Unregistered|DeviceTokenNotForTopic|ExpiredToken|device token is wrong|not a valid FCM registration token|UNREGISTERED/i.freeze

    Line = Struct.new(:platform, :total, :delivered, :recipient_failed, :other_failed, :waiting, keyword_init: true)
    Error = Struct.new(:platform, :code, :description, :recipient, :count, :last_at, keyword_init: true)
    Result = Struct.new(
      :state, :queue_size, :queue_capped, :oldest_waiting_at, :stuck, :last_delivered_at,
      :lines, :errors, :analysed_rows, keyword_init: true
    )

    def self.call(now: Time.zone.now)
      new(now).call
    end

    def self.recipient_error?(description)
      description.to_s.match?(RECIPIENT_ERROR)
    end

    # "Rpush::Apnsp8::Notification" => "APNs", "Rpush::Fcm::Notification" => "FCM"
    def self.platform(type)
      { 'Rpush::Apnsp8::Notification' => 'iOS (APNs)', 'Rpush::Fcm::Notification' => 'Android (FCM)' }.fetch(type.to_s, type.to_s.sub(/\ARpush::/, '').sub(/::Notification\z/, ''))
    end

    def initialize(now)
      @now = now
    end

    def call
      Guard.call do
        window = IdWindow.since(Rpush::Notification, @now - WINDOW, max_rows: MAX_ROWS)
        scope = window ? Rpush::Notification.where(id: window.range).where('created_at >= ?', @now - WINDOW) : Rpush::Notification.none
        groups = window ? grouped(scope) : []
        oldest = oldest_waiting_at
        stuck = oldest.present? && oldest < @now - STUCK_AFTER

        lines = lines(groups)
        errors = errors(scope)

        Result.new(
          state: state(lines, stuck),
          queue_size: queue_size,
          queue_capped: queue_size >= QUEUE_CAP,
          oldest_waiting_at: oldest,
          stuck: stuck,
          last_delivered_at: scope.where(delivered: true).maximum(:delivered_at),
          lines: lines,
          errors: errors,
          analysed_rows: window&.size.to_i
        )
      end
    end

    private

    # { type, delivered, failed, error_description } => count
    def grouped(scope)
      scope.group(:type, :delivered, :failed, Arel.sql('left(error_description, 150)'))
        .pluck(:type, :delivered, :failed, Arel.sql('left(error_description, 150)'), Arel.sql('count(*)'))
    end

    def lines(groups)
      groups.group_by(&:first).map do |type, rows|
        line = Line.new(platform: self.class.platform(type), total: 0, delivered: 0, recipient_failed: 0, other_failed: 0, waiting: 0)

        rows.each do |_, delivered, failed, description, count|
          line.total += count

          if delivered then line.delivered += count
          elsif !failed then line.waiting += count
          elsif self.class.recipient_error?(description) then line.recipient_failed += count
          else line.other_failed += count
          end
        end

        line
      end.sort_by(&:platform)
    end

    def errors(scope)
      scope.where(failed: true)
        .group(:type, :error_code, Arel.sql('left(error_description, 150)'))
        .order(Arel.sql('count(*) DESC'))
        .limit(TOP_ERRORS)
        .pluck(:type, :error_code, Arel.sql('left(error_description, 150)'), Arel.sql('count(*)'), Arel.sql('max(failed_at)'))
        .map do |type, code, description, count, at|
          Error.new(platform: self.class.platform(type), code: code, description: description,
                    recipient: self.class.recipient_error?(description), count: count, last_at: at&.in_time_zone)
        end
    end

    def waiting
      Rpush::Notification.where(delivered: false, failed: false)
        .where('deliver_after IS NULL OR deliver_after <= ?', @now)
    end

    def queue_size
      @queue_size ||= Rpush::Notification.from(waiting.select(:id).limit(QUEUE_CAP), :waiting).count
    end

    def oldest_waiting_at
      waiting.minimum(:created_at)&.in_time_zone
    end

    # :error when something is stuck or when half of the attempts or more failed for a
    # reason that is not the recipient's, :warning when some did or when nothing was sent
    def state(lines, stuck)
      return :error if stuck

      attempts = lines.sum { |line| line.delivered + line.recipient_failed + line.other_failed }
      other_failed = lines.sum(&:other_failed)

      return :warning if attempts.zero?
      return :ok if other_failed.zero?

      other_failed * 2 >= attempts ? :error : :warning
    end
  end
end
