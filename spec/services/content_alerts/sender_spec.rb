require 'rails_helper'

RSpec.describe ContentAlerts::Sender do
  include ActiveSupport::Testing::TimeHelpers

  let(:now) { Time.zone.parse('2026-12-10 14:00 Europe/Paris') } # a Thursday, within the hours
  let(:user) { create(:public_user, last_sign_in_at: now - 1.day, travel_distance: 10) }
  let(:paris) { { latitude: 48.86, longitude: 2.3522 } }
  let!(:request) { create(:solicitation, user: user, title: 'Imprimer mon curriculum', status: 'open', created_at: now - 3.days, **paris) }
  let!(:offer) { create(:contribution, title: 'Atelier curriculum gratuit', description: '', created_at: now - 2.hours, **paris) }
  let!(:alert) { create_alert(offer) }
  let(:pushes) { [] }

  def create_alert target, **attributes
    ContentAlert.create!({ user: user, action_id: request.id, target_id: target.id, kind: 'new_content', similarity: 0.7, status: 'approved', reviewed_at: now - 1.hour, created_at: now - 3.hours }.merge(attributes))
  end

  def send_alerts at: now
    described_class.new(now: at).call
  end

  before do
    create(:user_application, user: user, device_family: UserApplication::ANDROID)
    allow(NotificationJob).to receive(:perform_later) { |*args| pushes << args }
  end

  it 'sends the push with the title of the content, a short body and no author' do
    expect(send_alerts).to have_attributes(sent: 1)

    sender, title, body, = pushes.first
    expect(sender).to be_nil
    expect(title).to eq('Atelier curriculum gratuit')
    expect(body).to eq('Cela pourrait vous intéresser.')
    expect(pushes.flatten.map(&:to_s).join).not_to include('Imprimer mon curriculum')
    expect(alert.reload).to have_attributes(status: 'sent', sent_at: now)
  end

  it 'opens the content from the push' do
    send_alerts

    expect(pushes.first[5]).to include(instance: 'contribution', instance_id: offer.id)
  end

  it 'adds an in-app notification' do
    expect { send_alerts }.to change { user.inapp_notifications.where(context: 'content_alert').count }.by(1)
  end

  it 'sends only a validated alert' do
    alert.update_column(:status, 'proposed')

    expect(send_alerts).to have_attributes(sent: 0)
    expect(pushes).to be_empty
  end

  it 'sends nothing at night, and keeps the alert for the next run' do
    expect(send_alerts(at: Time.zone.parse('2026-12-10 21:30 Europe/Paris'))).to have_attributes(sent: 0)
    expect(send_alerts(at: Time.zone.parse('2026-12-10 08:59 Europe/Paris'))).to have_attributes(sent: 0)

    expect(alert.reload.status).to eq('approved')
  end

  it 'sends at 9:00 and not at 20:00' do
    expect(send_alerts(at: Time.zone.parse('2026-12-10 20:00 Europe/Paris'))).to have_attributes(sent: 0)
    expect(send_alerts(at: Time.zone.parse('2026-12-10 09:00 Europe/Paris'))).to have_attributes(sent: 1)
  end

  it 'does not send twice' do
    send_alerts

    expect { send_alerts }.not_to(change { pushes.size })
  end

  it 'expires an alert nobody validated in 48 hours, and a validated one that could not leave' do
    alert.update_columns(status: 'proposed', created_at: now - 49.hours)
    old = create_alert(create(:contribution, **paris), reviewed_at: now - 49.hours, created_at: now - 60.hours)

    expect(send_alerts).to have_attributes(expired: 2, sent: 0)
    expect([alert.reload.status, old.reload.status]).to eq(%w[expired expired])
  end

  describe 'checks made again at the sending' do
    it 'skips when the request was closed in the meantime' do
      request.update_column(:status, 'closed')

      expect(send_alerts).to have_attributes(sent: 0, skipped: 1)
      expect(alert.reload).to have_attributes(status: 'skipped', skipped_reason: 'closed')
    end

    it 'skips when the content is gone' do
      offer.update_column(:status, 'closed')

      send_alerts

      expect(alert.reload).to have_attributes(status: 'skipped', skipped_reason: 'gone')
    end

    it 'skips when the person is no longer eligible' do
      user.update_column(:last_sign_in_at, now - 200.days)

      send_alerts

      expect(alert.reload).to have_attributes(status: 'skipped', skipped_reason: 'ineligible')
    end

    it 'skips when the person blocked the author of the content' do
      UserBlockedUser.create!(user_id: user.id, blocked_user_id: offer.user_id)

      send_alerts

      expect(alert.reload).to have_attributes(status: 'skipped', skipped_reason: 'not_visible')
    end

    it 'skips, without a push, when the person turned the notifications off' do
      NotificationPermission.create!(user: user, permissions: { 'outing' => false, 'neighborhood' => false, 'action' => false })
      user.inapp_notifications.destroy_all
      allow(NotificationPermission).to receive(:notify_inapp?).and_return(false)

      send_alerts

      expect(pushes).to be_empty
      expect(alert.reload).to have_attributes(status: 'skipped', skipped_reason: 'disabled')
    end
  end

  describe 'caps' do
    def sent! target, at:, action: request
      ContentAlert.create!(user: user, action_id: action.id, target_id: target.id, kind: 'new_content', similarity: 0.7, status: 'sent', sent_at: at)
    end

    it 'sends one alert a day: the next waits' do
      sent!(create(:contribution, **paris), at: now - 3.hours)

      expect(send_alerts).to have_attributes(sent: 0, waiting: 1)
      expect(alert.reload.status).to eq('approved')
    end

    it 'counts the day in Paris time' do
      sent!(create(:contribution, **paris), at: Time.zone.parse('2026-12-09 23:30 Europe/Paris'))

      expect(send_alerts).to have_attributes(sent: 1)
    end

    it 'sends two alerts a week at most' do
      sent!(create(:contribution, **paris), at: now - 2.days)
      sent!(create(:contribution, **paris), at: now - 3.days)

      expect(send_alerts).to have_attributes(sent: 0, waiting: 1)
    end

    it 'sends three alerts at most for a request' do
      3.times { |i| sent!(create(:contribution, **paris), at: now - (10 + i).days) }

      expect(send_alerts).to have_attributes(sent: 0, waiting: 1)
    end

    it 'sends no alert the day the weekly push of the suggestions went out' do
      NextStepNotification.create!(user_id: user.id, channel: 'push', week_start: now.to_date.beginning_of_week, sent_at: now - 5.hours)

      expect(send_alerts).to have_attributes(sent: 0, waiting: 1)
    end

    it 'does not count the weekly email of the suggestions' do
      NextStepNotification.create!(user_id: user.id, channel: 'email', week_start: now.to_date.beginning_of_week, sent_at: now - 5.hours)

      expect(send_alerts).to have_attributes(sent: 1)
    end

    it 'sends the closest alert of a person first' do
      other = create(:contribution, title: 'Autre atelier', **paris)
      create_alert(other, similarity: 0.9)

      send_alerts

      expect(ContentAlert.sent.pluck(:target_id)).to eq([other.id])
    end
  end

  describe 'an event' do
    # Outing.future compares with the real clock: without it, the event (3 days after the fixed `now`) became a
    # past event when the real date went past it, and the test failed from then on.
    around { |example| travel_to(now) { example.run } }

    let!(:outing) { create(:outing, title: 'Atelier curriculum', metadata: { starts_at: now + 3.days }, **paris) }

    it 'sends an alert about an event to come' do
      alert.update_column(:status, 'skipped')
      create_alert(outing)

      expect(send_alerts).to have_attributes(sent: 1)
      expect(pushes.first[1]).to eq('Atelier curriculum')
      expect(pushes.first[5]).to include(instance: 'outing', instance_id: outing.id)
    end
  end
end
