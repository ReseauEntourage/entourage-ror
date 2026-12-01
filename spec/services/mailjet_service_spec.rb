require 'rails_helper'

describe MailjetService do
  let(:user) { create(:public_user) }

  def mailjet_event type, payload, email: user.email, time: Time.zone.parse('2026-11-30 10:15').to_i
    { 'event' => type, 'email' => email, 'time' => time, 'Payload' => payload.to_json }
  end

  # 5.3: the opening of a weekly digest
  describe 'open' do
    let(:notification) { create(:next_step_notification, user: user, channel: 'email', sent_at: Time.zone.parse('2026-11-30 09:00')) }

    it 'records the first opening of a digest' do
      described_class.handle_event(mailjet_event('open', { next_step_notification_id: notification.id }))

      expect(notification.reload.opened_at).to eq(Time.zone.parse('2026-11-30 10:15'))
    end

    it 'keeps the first opening when the digest is opened again' do
      described_class.handle_event(mailjet_event('open', { next_step_notification_id: notification.id }))
      described_class.handle_event(mailjet_event('open', { next_step_notification_id: notification.id }, time: Time.zone.parse('2026-12-01 08:00').to_i))

      expect(notification.reload.opened_at).to eq(Time.zone.parse('2026-11-30 10:15'))
    end

    it 'ignores an unknown digest, another email, and an opening sent for another address' do
      other = create(:next_step_notification, user: create(:public_user), channel: 'email')

      expect {
        described_class.handle_event(mailjet_event('open', { next_step_notification_id: 0 }))
        described_class.handle_event(mailjet_event('open', { type: 'planning_hebdo', user_id: user.id }))
        described_class.handle_event(mailjet_event('open', { next_step_notification_id: other.id }))
      }.not_to raise_error

      expect(other.reload.opened_at).to be_nil
    end

    it 'never records an opening on a push' do
      push = create(:next_step_notification, user: user, channel: 'push')

      described_class.handle_event(mailjet_event('open', { next_step_notification_id: push.id }))

      expect(push.reload.opened_at).to be_nil
    end
  end

  describe 'unsub' do
    it 'still unsubscribes from the category of the email' do
      described_class.handle_event(mailjet_event('unsub', { unsubscribe_category: 'next_step_digest', next_step_notification_id: 1 }))

      expect(EmailPreferencesService.accepts_emails?(user: user, category: :next_step_digest)).to be false
      expect(EmailPreferencesService.accepts_emails?(user: user, category: :default)).to be true
    end
  end
end
