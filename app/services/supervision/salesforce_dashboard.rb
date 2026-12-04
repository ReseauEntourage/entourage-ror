module Supervision
  # What could not be synchronized with Salesforce, and why: a summary of
  # salesforce_sync_failures (the list itself is paginated by the controller).
  # Failures are only recorded since this table exists: older ones are not known.
  class SalesforceDashboard
    # this many records failing within a day: probably one cause for all of them
    ERROR_THRESHOLD = 10
    RECENT = 24.hours
    # the causes are counted on this many failures at most
    SAMPLE = 2_000

    Group = Struct.new(:error_class, :reason, :count, :record_types, :last_failed_at, keyword_init: true)
    Result = Struct.new(:state, :total, :last_24h, :by_type, :groups, :oldest_failed_at, :sampled, keyword_init: true)

    def self.call(now: Time.zone.now)
      new(now).call
    end

    def initialize(now)
      @now = now
    end

    def call
      Guard.call do
        total = SalesforceSyncFailure.count
        last_24h = SalesforceSyncFailure.where('last_failed_at >= ?', @now - RECENT).count

        Result.new(
          state: state(total, last_24h),
          total: total,
          last_24h: last_24h,
          by_type: SalesforceSyncFailure.group(:record_type).order(Arel.sql('count(*) DESC')).count,
          groups: groups,
          oldest_failed_at: SalesforceSyncFailure.minimum(:first_failed_at),
          sampled: total > SAMPLE
        )
      end
    end

    private

    def state(total, last_24h)
      return :ok if total.zero?

      last_24h >= ERROR_THRESHOLD ? :error : :warning
    end

    def groups
      SalesforceSyncFailure.recent.limit(SAMPLE).to_a.group_by { |failure| [failure.error_class, failure.reason] }.map do |(error_class, reason), failures|
        Group.new(
          error_class: error_class, reason: reason, count: failures.size,
          record_types: failures.map(&:record_type).tally, last_failed_at: failures.map(&:last_failed_at).max
        )
      end.sort_by { |group| -group.count }
    end
  end
end
