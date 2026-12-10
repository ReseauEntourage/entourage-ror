module ContentAlerts
  # Sends the alerts a moderator validated (or that were validated at once in auto mode), at each hourly run
  # (design.md of add-new-content-alerts, decision 6). Between 9 am and 8 pm, Paris time; the checks are made again
  # at the moment of the sending, since hours may have passed since the validation:
  # the person is still eligible, the request or offer still open, the content still visible, the caps are met.
  #
  # An alert that cannot be sent yet (outside the hours, a cap reached, a push of the suggestions sent today) waits,
  # and expires EXPIRY after its validation (an alert nobody validated expires too).
  class Sender
    Result = Struct.new(:sent, :skipped, :waiting, :expired, keyword_init: true) do
      def to_s
        "sent=#{sent} skipped=#{skipped} waiting=#{waiting} expired=#{expired}"
      end
    end

    def initialize now: Time.current
      @now = now
    end

    # @return [Result]
    def call
      result = Result.new(sent: 0, skipped: 0, waiting: 0, expired: expire)
      return result unless Settings.sending_hour?(@now)

      # the closest first (find_each would ignore the order): the daily cap keeps the best of a person
      ContentAlert.approved.order(similarity: :desc, id: :asc).to_a.each do |alert|
        case send_one(alert)
        when :sent then result.sent += 1
        when :skipped then result.skipped += 1
        else result.waiting += 1
        end
      end

      result
    end

    private

    def expire
      limit = @now - Settings::EXPIRY

      ContentAlert.proposed.where('created_at < ?', limit).update_all(status: 'expired', updated_at: @now) +
        ContentAlert.approved.where('COALESCE(reviewed_at, created_at) < ?', limit).update_all(status: 'expired', updated_at: @now)
    end

    # @return [Symbol] :sent, :skipped or :waiting
    def send_one alert
      user = User.find_by(id: alert.user_id)
      action = Entourage.unscoped.find_by(id: alert.action_id)
      target = alert.target_record

      return skip(alert, 'ineligible') unless user && NextSteps::Notifications::Eligibility.eligible?(user, now: @now) && !user.blocked?
      return skip(alert, 'closed') unless action && action.status.to_s == 'open'
      return skip(alert, 'gone') unless target

      reason = Visibility.new(user, now: @now).reason(action, target)
      return skip(alert, reason.to_s) if reason

      return :waiting if capped?(alert, user)

      deliver(alert, user, target)
    end

    def skip alert, reason
      alert.skip!(reason, at: @now)

      :skipped
    end

    # one alert a day, two a week, three for a request, and none on a day when the weekly push of the suggestions was
    # sent (no two push the same day); the plafond of that weekly push itself is not touched (separate caps)
    def capped? alert, user
      day = ContentAlert.day_range(@now)
      week = ContentAlert.week_range(@now)

      return true if ContentAlert.sent_between(*day).where(user_id: user.id).count >= Settings.daily_cap
      return true if ContentAlert.sent_between(*week).where(user_id: user.id).count >= Settings.weekly_cap
      return true if ContentAlert.sent.where(action_id: alert.action_id).count >= Settings.per_action_cap

      NextStepNotification.sent.where(user_id: user.id, channel: 'push', sent_at: day[0]...day[1]).exists?
    end

    def deliver alert, user, target
      # the row is reserved before the sending: a run played twice sends nothing twice
      reserved = ContentAlert.where(id: alert.id, status: 'approved').update_all(status: 'sent', sent_at: @now, updated_at: @now)
      return :waiting unless reserved == 1

      delivered = Notification.new(user, target).deliver

      return :sent if delivered

      alert.reload.skip!('disabled', at: @now)
      :skipped
    rescue StandardError
      # nothing left the process: give the row back, the next run tries again
      ContentAlert.where(id: alert.id, status: 'sent').update_all(status: 'approved', sent_at: nil)
      raise
    end
  end
end
