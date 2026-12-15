require Rails.root.join('lib/tasks/outing_tasks').to_s

# The weekly sends of one user (EN-9874, EN-9875; design.md, decision 3),
# enqueued by `rake next_steps:notify` on Monday morning, 9 or 10 (Paris time):
# 1. eligibility checked again, it may have changed since the enqueue;
# 2. channels known before the engine runs: no channel, the planning only;
# 3. during the welcome journey, the planning only, before the engine runs:
#    the card may show a hero then, but the Monday announces none, and the job
#    never starts the 7 days of a hero the user has not seen;
# 4. the hero set by NextSteps::Current#call, so that the card of the app
#    shows the announced suggestion; nothing to announce, the planning only;
# 5. each channel reserved (unique row per week), sent, then marked sent:
#    a job run twice sends nothing twice, a retry takes the unsent row back;
# 6. no digest (unsubscribed, stopped, no address): the planning instead.
class NextStepNotificationJob
  include Sidekiq::Worker

  sidekiq_options retry: 3, queue: :default

  # @param week_start [String] the Monday, "YYYY-MM-DD"
  def perform user_id, week_start
    @week_start = Date.parse(week_start.to_s)
    @user = User.find_by(id: user_id)
    @now = Time.zone.now
    return unless user && NextSteps::Notifications::Eligibility.eligible?(user, now: now)

    email = email_possible?
    device = device_possible?
    return send_planning unless email || device
    return send_planning unless Onboarding::Journey.new(user, now: now).removed?

    hero = NextSteps::Current.new(user, now: now).call
    return send_planning unless hero

    item = NextSteps::Notifications::Item.from(hero)

    if device && NextSteps::Notifications::Push.allowed?(user, item)
      send_once('push', hero) { NextSteps::Notifications::Push.deliver(user, item) }
    end

    email ? send_digest(hero) : send_planning
  end

  private

  attr_reader :user, :week_start, :now

  def email_possible?
    user.email.present? &&
      EmailPreferencesService.accepts_emails?(user: user, category: :next_step_digest) &&
      !NextSteps::Notifications::EmailSunset.stopped?(user)
  end

  def device_possible?
    !user.blocked? && UserServices::UserApplications.new(user: user).app_tokens.any?
  end

  def send_digest hero
    others = NextSteps::Current.new(user, now: now).others
    content = NextSteps::Notifications::Content.new(user, hero: hero, others: others, need_title: NextSteps::Need.for(user, now: now)&.title)

    send_once('email', hero, others: content.frozen_others) do |notification|
      MemberMailer.next_step_digest(notification, content.variables).deliver_now
    end
  end

  # The planning of today, on its own conditions (45 days, something upcoming)
  def send_planning
    return unless OutingTasks.planning_recipient?(user)
    return unless EmailPreferencesService.accepts_emails?(user: user, category: :default)

    action_ids, outing_ids = OutingTasks.upcoming_ids_for_user(user)
    return unless action_ids.any? || outing_ids.any?

    send_once('planning') { MemberMailer.weekly_planning(user, action_ids, outing_ids).deliver_later }
  end

  # Reserves the row of the channel for the week, sends, then marks it sent.
  # The block returns false when there was nothing to send: the row is removed.
  def send_once channel, hero = nil, others: []
    notification = NextStepNotification.find_by(user_id: user.id, channel: channel, week_start: week_start)
    return if notification&.sent?

    if notification
      # a retry: the row of the failed attempt, with what is sent now
      notification.update!(others: others) if notification.others != others.as_json
    else
      begin
        notification = NextStepNotification.create!(attributes(channel, hero, others))
      rescue ActiveRecord::RecordNotUnique
        # another run of the same week reserved it first
        return
      end
    end

    begin
      sent = yield(notification)
    rescue StandardError => e
      notification.update_columns(failed_at: Time.zone.now, error: "#{e.class}: #{e.message}".truncate(1_000), updated_at: Time.zone.now)
      Sentry.capture_exception(e)
      Rails.logger.error("next_step_notification.failed user_id=#{user.id} channel=#{channel} error=#{e.class}")
      raise
    end

    return notification.destroy if sent == false

    notification.update!(sent_at: Time.zone.now, failed_at: nil, error: nil)
    log(notification)
  end

  def attributes channel, hero, others
    segment = NextSteps::EffectiveSegment.for(user)

    {
      user: user,
      channel: channel,
      week_start: week_start,
      next_step: hero,
      kind: hero&.kind,
      target_type: hero&.target_type,
      target_id: hero&.target_id,
      target_ids: hero&.target_ids || [],
      segment: segment.segment,
      sub_segment: segment.sub_segment,
      segment_source: segment.source,
      profile: hero&.profile,
      others: others
    }
  end

  # One line per send, without content (design.md, decision 12)
  def log notification
    Rails.logger.info(
      "next_step_notification.sent user_id=#{user.id} channel=#{notification.channel} " \
      "segment=#{notification.segment.inspect} segment_source=#{notification.segment_source}"
    )
  end
end
