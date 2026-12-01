module NextSteps
  module Notifications
    # The weekly wave (design.md, decision 1), run every hour by
    # `rake next_steps:notify` (Heroku Scheduler only knows UTC: a daily task
    # would run at 9 in winter and 10 in summer). Only the Monday 9 o'clock
    # run, Paris time, acts: no catching up. It enqueues one
    # NextStepNotificationJob per eligible user without a row this week. Once
    # the wave is enqueued, a second run the same Monday enqueues no one; the
    # jobs are idempotent anyway.
    module Weekly
      TIME_ZONE = 'Europe/Paris'.freeze
      SEND_HOUR = 9
      TIERS = [30, 90, 180].freeze

      class << self
        # @return [Integer] the users enqueued
        def call now: Time.zone.now
          return 0 unless Notifications.enabled?
          return 0 unless send_time?(now)

          week_start = NextStepNotification.week_start_for(now)
          return 0 if wave_enqueued?(week_start)

          count = 0
          pending(now, week_start).find_each do |user|
            NextStepNotificationJob.perform_async(user.id, week_start.iso8601)
            count += 1
          end

          mark_wave_enqueued(week_start)
          Rails.logger.info("next_step_notification.wave week_start=#{week_start} enqueued=#{count}")
          count
        end

        def send_time? now
          local = now.in_time_zone(TIME_ZONE)

          local.monday? && local.hour == SEND_HOUR
        end

        # DRY_RUN: whatever the hour and the flag, enqueues nothing and runs
        # no engine (which writes). Aggregates only: no identifier, no content.
        # @return [Hash]
        def dry_run now: Time.zone.now
          eligible = Eligibility.users(now: now)
          target = Eligibility.users(now: now, max_inactive_days: Eligibility::MAX_INACTIVE_DAYS_CAP)
          digest_category = EmailPreferencesService.category_id(:next_step_digest)

          {
            eligible: eligible.count,
            max_inactive_days: Eligibility.max_inactive_days,
            by_tier: TIERS.to_h { |days| ["#{days}_days", target.where('users.last_sign_in_at > ?', now - days.days).count] },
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

        def wave_key week_start
          "next_steps:notify:#{week_start.iso8601}"
        end

        def wave_enqueued? week_start
          $redis.exists?(wave_key(week_start))
        end

        def mark_wave_enqueued week_start
          $redis.set(wave_key(week_start), Time.zone.now.iso8601, ex: 2.days.to_i)
        end
      end
    end
  end
end
