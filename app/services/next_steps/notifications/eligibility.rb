module NextSteps
  module Notifications
    # Who receives the weekly sends (design.md, decision 2): validated, not
    # deleted, not team (no targeting profile counts as eligible, as in the
    # engagement segments), signed in within the inactivity limit. No control
    # group. The same rule leaves the eligible users out of the weekly planning
    # task (decision 7).
    #
    # The limit is NEXT_STEPS_NOTIFICATIONS_MAX_INACTIVE_DAYS: 30 by default,
    # raised by hand (30, 90, 180) and capped at 180, the target of the spec.
    # NEXT_STEPS_NOTIFICATIONS_ONLY_USER_IDS, when set, restricts the sends to
    # these accounts, for a first real send on test accounts.
    module Eligibility
      DEFAULT_MAX_INACTIVE_DAYS = 30
      MAX_INACTIVE_DAYS_CAP = 180

      class << self
        # @param max_inactive_days [Integer] the current tier by default
        # @return [ActiveRecord::Relation<User>]
        def users now: Time.zone.now, max_inactive_days: self.max_inactive_days
          scope = User
            .validated
            .where(deleted: false)
            .where("users.targeting_profile IS NULL OR users.targeting_profile != 'team'")
            .where('users.last_sign_in_at > ?', now - max_inactive_days.days)

          ids = only_user_ids
          ids ? scope.where(id: ids) : scope
        end

        def eligible? user, now: Time.zone.now
          users(now: now).where(id: user.id).exists?
        end

        def max_inactive_days
          days = Integer(ENV['NEXT_STEPS_NOTIFICATIONS_MAX_INACTIVE_DAYS'].presence || DEFAULT_MAX_INACTIVE_DAYS, exception: false)

          (days || DEFAULT_MAX_INACTIVE_DAYS).clamp(0, MAX_INACTIVE_DAYS_CAP)
        end

        # @return [Array<Integer>, nil] nil when the variable is not set
        def only_user_ids
          value = ENV['NEXT_STEPS_NOTIFICATIONS_ONLY_USER_IDS'].presence
          return unless value

          value.split(/[\s,]+/).filter_map { |id| Integer(id, exception: false) }
        end
      end
    end
  end
end
