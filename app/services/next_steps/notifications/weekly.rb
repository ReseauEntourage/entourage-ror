module NextSteps
  module Notifications
    # The weekly wave (design.md, decision 1), run once a day by
    # `rake next_steps:notify` (Heroku Scheduler, 08:00 UTC: Heroku only knows
    # UTC, so the run is at 9 Paris time in winter and 10 in summer, an hour of
    # difference the team accepts). Only the Monday run between 9:00 and 10:59,
    # Paris time, acts: no catching up. It enqueues one
    # NextStepNotificationJob per eligible user without a row this week. No
    # lock: a second run the same Monday enqueues useless jobs for the users
    # who have no row yet, but the jobs are idempotent (unique row per user,
    # channel and week): no send is doubled.
    module Weekly
      TIME_ZONE = 'Europe/Paris'.freeze
      SEND_HOURS = (9..10).freeze

      class << self
        # @return [Integer] the users enqueued
        def call now: Time.zone.now
          return 0 unless Notifications.enabled?
          return 0 unless send_time?(now)

          week_start = NextStepNotification.week_start_for(now)

          count = 0
          pending(now, week_start).find_each do |user|
            NextStepNotificationJob.perform_async(user.id, week_start.iso8601)
            count += 1
          end

          Rails.logger.info("next_step_notification.wave week_start=#{week_start} enqueued=#{count}")
          count
        end

        def send_time? now
          local = now.in_time_zone(TIME_ZONE)

          local.monday? && SEND_HOURS.cover?(local.hour)
        end

        # DRY_RUN: whatever the hour and the flag, enqueues nothing and runs
        # no engine (which writes). Aggregates only: no identifier, no content.
        # @return [Hash]
        def dry_run now: Time.zone.now
          eligible = Eligibility.users(now: now)
          digest_category = EmailPreferencesService.category_id(:next_step_digest)

          {
            eligible: eligible.count,
            with_email: eligible.where("users.email IS NOT NULL AND users.email != ''").count,
            with_device: eligible.where(id: UserApplication.where(device_family: [UserApplication::ANDROID, UserApplication::IOS]).select(:user_id)).count,
            unsubscribed_from_digest: eligible.where(id: EmailPreference.where(email_category_id: digest_category, subscribed: false).select(:user_id)).count,
            digest_stopped: digest_stopped_count(eligible)
          }
        end

        private

        def pending now, week_start
          Eligibility.users(now: now).where.not(id: NextStepNotification.where(week_start: week_start).select(:user_id))
        end

        # only the users with enough digests sent can be stopped
        def digest_stopped_count eligible
          after = EmailSunset.after
          return 0 if after.zero?

          candidates = NextStepNotification.sent.where(channel: 'email').group(:user_id).having('count(*) >= ?', after).select(:user_id)

          eligible.where(id: candidates).find_each.count { |user| EmailSunset.stopped?(user) }
        end
      end
    end
  end
end
