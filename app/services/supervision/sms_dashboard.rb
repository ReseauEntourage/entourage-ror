module Supervision
  # Did the SMS (sign-up codes, invitations...) really leave? Read from sms_deliveries,
  # for the super admin supervision pages (Admin::SupervisionController#sms).
  #
  # "Ok" only means that the provider (AWS SNS, Nexmo...) accepted the message: the
  # table can not tell whether the handset received it. Phone numbers are never read
  # here, only counts.
  #
  # sms_deliveries has no index but its primary key: the analysis is bounded by ids
  # (see IdWindow), DAYS days at most and MAX_ROWS rows at most.
  class SmsDashboard
    DAYS = 7
    MAX_ROWS = 200_000
    # providers that do not send any real SMS
    FAKE_PROVIDERS = %w(logs Slack).freeze

    Day = Struct.new(:date, :total, :failed, keyword_init: true)
    Line = Struct.new(:provider, :sms_type, :total, :failed, :last_failure_at, keyword_init: true)
    Result = Struct.new(
      :state, :last_24h_total, :last_24h_failed, :last_sent_at, :last_failure_at,
      :days, :lines, :provider, :secondary_provider, :config_warning, :analysed_rows,
      keyword_init: true
    )

    def self.call(now: Time.zone.now)
      new(now).call
    end

    def initialize(now)
      @now = now
    end

    def call
      Guard.call do
        window = IdWindow.since(SmsDelivery, @now - DAYS.days, max_rows: MAX_ROWS)
        scope = window ? SmsDelivery.where(id: window.range).where('created_at >= ?', @now - DAYS.days) : SmsDelivery.none
        last_24h = scope.where('created_at >= ?', @now - 24.hours)

        total = last_24h.count
        failed = last_24h.where.not(status: 'Ok').count

        Result.new(
          state: state(total, failed),
          last_24h_total: total,
          last_24h_failed: failed,
          last_sent_at: scope.maximum(:created_at),
          last_failure_at: scope.where.not(status: 'Ok').maximum(:created_at),
          days: days(scope),
          lines: lines(scope),
          provider: ENV['SMS_PROVIDER'],
          secondary_provider: ENV['SMS_PROVIDER_SECONDARY'].presence,
          config_warning: config_warning,
          analysed_rows: window&.size.to_i
        )
      end
    end

    private

    # :error when half of the SMS or more failed in the last 24 hours, :warning when
    # some did or when none was sent, :idle when it is expected (no real provider)
    def state(total, failed)
      return :idle if fake_provider?
      return :warning if total.zero?
      return :ok if failed.zero?

      failed * 2 >= total ? :error : :warning
    end

    def fake_provider?
      ENV['SMS_PROVIDER'].blank? || FAKE_PROVIDERS.include?(ENV['SMS_PROVIDER'])
    end

    def config_warning
      return unless fake_provider?

      "SMS_PROVIDER = #{ENV['SMS_PROVIDER'].presence || 'non défini'} : aucun SMS réel n'est envoyé par cet environnement."
    end

    def local_day
      "DATE(created_at AT TIME ZONE 'UTC' AT TIME ZONE '#{Time.zone.tzinfo.name}')"
    end

    def days(scope)
      scope.group(Arel.sql(local_day))
        .pluck(Arel.sql(local_day), Arel.sql('count(*)'), Arel.sql("count(*) FILTER (WHERE status <> 'Ok')"))
        .map { |date, total, failed| Day.new(date: date, total: total, failed: failed) }
        .sort_by(&:date).reverse
    end

    def lines(scope)
      scope.group(:provider, :sms_type)
        .pluck(:provider, :sms_type, Arel.sql('count(*)'), Arel.sql("count(*) FILTER (WHERE status <> 'Ok')"),
               Arel.sql("max(created_at) FILTER (WHERE status <> 'Ok')"))
        .map { |provider, type, total, failed, at| Line.new(provider: provider, sms_type: type, total: total, failed: failed, last_failure_at: at&.in_time_zone) }
        .sort_by { |line| [-line.failed, -line.total] }
    end
  end
end
