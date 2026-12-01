module NextSteps
  # Daily check of what the engine relies on (design.md, decision 13), run by
  # `rake next_steps:alert` on Heroku Scheduler. Warns Sentry when:
  # - no papotage is scheduled within 7 days: the fallback would be missing;
  # - the segments were last computed more than 2 days ago: the segments task
  #   failed or was refused (stale engagement data);
  # - the weekly sends are on, and the Monday of this week ended without any
  #   send: the 9 o'clock run was skipped (EN-9874, design.md decision 12).
  module Alert
    PAPOTAGE_HORIZON = 7.days
    SEGMENTS_MAX_AGE = 2.days

    # @return [Array<String>] the warnings sent
    def self.call now: Time.zone.now
      warnings = []

      upcoming = Outing.active.where("metadata->>'starts_at' BETWEEN ? AND ?", now, now + PAPOTAGE_HORIZON)
      warnings << 'no papotage is scheduled within 7 days' if Papotages.ids(upcoming).empty?

      latest = UserSegment.maximum(:segment_computed_at)
      warnings << "engagement segments were last computed at #{latest || 'no date'}" if latest.nil? || latest < now - SEGMENTS_MAX_AGE

      monday = missed_weekly_sends(now)
      warnings << "no weekly suggestion was sent on Monday #{monday}" if monday

      warnings.each { |warning| Sentry.capture_message("next_steps: #{warning}", level: :warning) }
      warnings
    end

    # @return [Date, nil] the Monday of this week, once over without any send
    def self.missed_weekly_sends now
      return unless Notifications.enabled?

      today = now.in_time_zone(Notifications::Weekly::TIME_ZONE).to_date
      monday = today.beginning_of_week(:monday)
      return if today == monday

      monday unless NextStepNotification.where(week_start: monday).exists?
    end
  end
end
