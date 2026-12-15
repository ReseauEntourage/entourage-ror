module Supervision
  # The pulse of the platform: how many sign-ups, messages, actions and outings per day,
  # and whether yesterday is in line with the same weekday over the 4 previous weeks. A
  # sudden drop usually means something broke upstream (SMS, API, app release...).
  # For the super admin supervision pages (Admin::SupervisionController#activity).
  #
  # Everything is counted by day (Paris time) over the last WEEKS * 7 + 1 days, from the
  # existing indexes (chat_messages and entourages: created_at). users has no index on
  # created_at: it is bounded by ids (IdWindow). Sessions are not counted:
  # session_histories has no index on its date, a full scan would be needed.
  class ActivityDashboard
    SHOWN_DAYS = 14
    WEEKS = 4
    # below this reference, a drop means nothing
    MIN_REFERENCE = 5
    WARNING_RATIO = 0.7
    ERROR_RATIO = 0.5

    Metric = Struct.new(:key, :label, :counts, :today, :yesterday, :reference, :state, keyword_init: true) do
      def ratio
        reference.to_f.zero? ? nil : (yesterday * 100.0 / reference).round
      end
    end
    Result = Struct.new(:state, :metrics, :days, :yesterday, keyword_init: true)

    def self.call(today: Time.zone.today)
      new(today).call
    end

    def initialize(today)
      @today = today
      @yesterday = today - 1
      @from = @yesterday - WEEKS * 7
    end

    def call
      Guard.call do
        metrics = [
          metric(:signups, 'Inscriptions', signups),
          metric(:messages, 'Messages envoyés', daily(ChatMessage.unscoped.where(message_type: 'text'))),
          metric(:actions, 'Actions créées', daily(Entourage.unscoped.where(group_type: 'action'))),
          metric(:outings, 'Événements créés', daily(Entourage.unscoped.where(group_type: 'outing')))
        ]

        Result.new(
          state: metrics.map(&:state).max_by { |state| RANK.fetch(state) },
          metrics: metrics,
          # computed once a day (Supervision::Snapshot): the current day would be shown almost empty
          days: ((@yesterday - SHOWN_DAYS + 1)..@yesterday).to_a.reverse,
          yesterday: @yesterday
        )
      end
    end

    private

    RANK = { ok: 0, warning: 1, error: 2 }.freeze

    def since
      @since ||= @from.in_time_zone.beginning_of_day
    end

    def day_sql
      "DATE(created_at AT TIME ZONE 'UTC' AT TIME ZONE '#{Time.zone.tzinfo.name}')"
    end

    def daily(scope)
      scope.where('created_at >= ?', since).group(Arel.sql(day_sql)).pluck(Arel.sql(day_sql), Arel.sql('count(*)')).to_h
    end

    def signups
      window = IdWindow.since(User, since)
      return {} unless window

      daily(User.unscoped.where(id: window.range))
    end

    def metric(key, label, counts)
      reference = reference(counts)
      yesterday = counts.fetch(@yesterday, 0)

      Metric.new(
        key: key, label: label, counts: counts, today: counts.fetch(@today, 0), yesterday: yesterday,
        reference: reference, state: state(yesterday, reference)
      )
    end

    # average of the same weekday over the previous weeks
    def reference(counts)
      values = (1..WEEKS).map { |week| counts.fetch(@yesterday - 7 * week, 0) }

      values.sum / values.size.to_f
    end

    def state(yesterday, reference)
      return :ok if reference < MIN_REFERENCE
      return :error if yesterday < reference * ERROR_RATIO
      return :warning if yesterday < reference * WARNING_RATIO

      :ok
    end
  end
end
