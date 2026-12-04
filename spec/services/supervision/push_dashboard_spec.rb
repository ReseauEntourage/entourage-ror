require 'rails_helper'

describe Supervision::PushDashboard do
  let(:now) { Time.zone.parse('2026-12-04 12:00') }
  let(:fcm) { 'Rpush::Fcm::Notification' }
  let(:apns) { 'Rpush::Apnsp8::Notification' }

  def push(type: fcm, at: now - 1.hour, delivered: false, failed: false, error: nil, code: nil, deliver_after: nil)
    Rpush::Notification.insert_all([{
      type: type, app_id: 1, device_token: 'token', delivered: delivered, failed: failed,
      delivered_at: (at if delivered), failed_at: (at if failed), error_code: code, error_description: error,
      deliver_after: deliver_after, created_at: at, updated_at: at
    }])
  end

  subject(:result) { described_class.call(now: now) }

  it 'is ok when the notifications are delivered' do
    3.times { push(delivered: true) }
    push(type: apns, delivered: true)

    expect(result.state).to eq :ok
    expect(result.lines.map { |l| [l.platform, l.delivered] }).to eq [['Android (FCM)', 3], ['iOS (APNs)', 1]]
    expect(result.queue_size).to eq 0
    expect(result.last_delivered_at).to be_within(1.second).of(now - 1.hour)
  end

  it 'is in error when a notification waits for too long: Rpush is not running' do
    push(at: now - 2.hours)
    push(delivered: true)

    expect(result.state).to eq :error
    expect(result.stuck).to be true
    expect(result.queue_size).to eq 1
    expect(result.oldest_waiting_at).to be_within(1.second).of(now - 2.hours)
  end

  it 'does not count as stuck a notification that is recent or scheduled for later' do
    push(at: now - 1.minute)
    push(at: now - 2.hours, deliver_after: now + 1.hour)
    push(delivered: true)

    expect(result.state).to eq :ok
    expect(result.queue_size).to eq 1
  end

  it "does not blame the platform for the recipients' invalid tokens" do
    5.times { push(delivered: true) }
    5.times { push(type: apns, failed: true, code: 400, error: 'BadDeviceToken') }
    push(failed: true, code: 404, error: 'UNREGISTERED')

    expect(result.state).to eq :ok
    expect(result.lines.sum(&:recipient_failed)).to eq 6
    expect(result.lines.sum(&:other_failed)).to eq 0
  end

  it 'warns on failures that are not the recipients, and is in error when they are the majority' do
    5.times { push(delivered: true) }
    push(failed: true, code: 429, error: 'Too many requests')

    expect(result.state).to eq :warning

    5.times { push(failed: true, code: 401, error: 'Unauthorized, Bearer token could not be validated.') }

    result = described_class.call(now: now) # not the memoized one

    expect(result.state).to eq :error
    expect(result.errors.first).to have_attributes(platform: 'Android (FCM)', code: 401, recipient: false, count: 5)
  end

  it 'warns when nothing was sent in the last 24 hours' do
    push(delivered: true, at: now - 3.days)

    expect(result.state).to eq :warning
    expect(result.lines).to be_empty
  end

  it 'only analyses the window' do
    push(delivered: true, at: now - 3.days)
    push(failed: true, code: 401, error: 'Unauthorized', at: now - 2.days)
    push(delivered: true)

    expect(result.lines.sum(&:total)).to eq 1
    expect(result.state).to eq :ok
  end

  describe '.recipient_error?' do
    it 'tells the recipient errors from the others' do
      expect(described_class.recipient_error?('BadDeviceToken')).to be true
      expect(described_class.recipient_error?('Unregistered')).to be true
      expect(described_class.recipient_error?('The sender ID was mismatched. It seems the device token is wrong.')).to be true
      expect(described_class.recipient_error?('InvalidProviderToken')).to be false
      expect(described_class.recipient_error?(nil)).to be false
    end
  end
end
