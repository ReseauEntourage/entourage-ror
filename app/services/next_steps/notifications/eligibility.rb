module NextSteps
  module Notifications
    # Who receives the weekly sends (design.md, decision 2): validated, not
    # deleted, not team (no targeting profile counts as eligible, as in the
    # engagement segments), signed in within the inactivity limit. No control
    # group. The same rule leaves the eligible users out of the weekly planning
    # task (decision 7).
    #
    # The limit is 180 days of inactivity from the first Monday, with no tiers
    # (decision of 02/12/2026).
    # NEXT_STEPS_NOTIFICATIONS_ONLY_USER_IDS, when set, restricts the sends to
    # these accounts, for a first real send on test accounts.
    module Eligibility
      MAX_INACTIVE_DAYS = 180

      class << self
        # @return [ActiveRecord::Relation<User>]
        def users now: Time.zone.now
          scope = User
            .validated
            .where(deleted: false)
            .where("users.targeting_profile IS NULL OR users.targeting_profile != 'team'")
            .where('users.last_sign_in_at > ?', now - MAX_INACTIVE_DAYS.days)

          ids = only_user_ids
          ids ? scope.where(id: ids) : scope
        end

        def eligible? user, now: Time.zone.now
          users(now: now).exists?(id: user.id)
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
