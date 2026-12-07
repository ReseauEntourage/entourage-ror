module MailjetService
  # Events of the Mailjet webhook: "unsub" (unsubscribe), and "open" for the
  # weekly suggestion digest (EN-9874, design.md decision 8).
  def self.handle_event payload
    email = payload['email']
    event = payload['event']

    return unless email.present? && email.include?("@")

    case event
    when 'unsub'
      category = JSON.parse(payload['Payload'])['unsubscribe_category'] rescue :default

      handle_unsub(email, category)
    when 'open'
      handle_open(email, payload)
    end
  end

  private

  def self.handle_unsub email, category
    User.where(email: email).each do |user|
      EmailPreferencesService.update_subscription(user: user, subscribed: false, category: category)
    end
  end

  # The first opening of a digest, once. Only for the address it was sent to:
  # the webhook is public, and the identifiers follow each other.
  def self.handle_open email, payload
    notification_id = JSON.parse(payload['Payload'].to_s)['next_step_notification_id'] rescue nil
    return unless notification_id

    opened_at = payload['time'].present? ? Time.zone.at(payload['time'].to_i) : Time.zone.now

    NextStepNotification
      .where(id: notification_id, channel: 'email', opened_at: nil)
      .where(user_id: User.where(email: email).select(:id))
      .update_all(opened_at: opened_at, updated_at: Time.zone.now)
  end
end
