module NextSteps
  module Notifications
    # Stops the digest of a user who no longer reads it (design.md, decision 8):
    # mailbox providers send to spam the sender whose messages are no longer
    # read, which would hurt every email of Entourage. Stopped when none of the
    # last NEXT_STEPS_EMAIL_SUNSET_AFTER digests sent (4 by default, 0 turns the
    # rule off) was opened, and the user has not signed in since the last one.
    # No state of its own: a sign-in lifts it. Clicks are not measured
    # (decision 5); the push is never stopped.
    module EmailSunset
      DEFAULT_AFTER = 4

      class << self
        def stopped? user
          count = after
          return false if count.zero?

          last_sent = NextStepNotification.sent.where(user_id: user.id, channel: 'email').order(sent_at: :desc).limit(count).to_a
          return false if last_sent.size < count
          return false if last_sent.any? { |notification| notification.opened_at.present? }

          user.last_sign_in_at.nil? || user.last_sign_in_at < last_sent.first.sent_at
        end

        def after
          value = Integer(ENV['NEXT_STEPS_EMAIL_SUNSET_AFTER'].presence || DEFAULT_AFTER, exception: false)

          [value || DEFAULT_AFTER, 0].max
        end
      end
    end
  end
end
