require 'rails_helper'

describe Supervision::SmsDashboard do
  let(:now) { Time.zone.parse('2026-12-04 12:00') }

  around do |example|
    previous = ENV.to_h.slice('SMS_PROVIDER', 'SMS_PROVIDER_SECONDARY')
    ENV['SMS_PROVIDER'] = 'AWS'
    ENV.delete('SMS_PROVIDER_SECONDARY')
    example.run
    ENV['SMS_PROVIDER'] = previous['SMS_PROVIDER']
    ENV['SMS_PROVIDER_SECONDARY'] = previous['SMS_PROVIDER_SECONDARY']
  end

  def sms(status: 'Ok', at: now - 1.hour, type: 'welcome', provider: 'AWS')
    SmsDelivery.create!(phone_number: '+33600000000', status: status, sms_type: type, provider: provider, created_at: at)
  end

  subject(:result) { described_class.call(now: now) }

  it 'is ok when every SMS of the last 24 hours was accepted' do
    3.times { sms }

    expect(result.state).to eq :ok
    expect(result.last_24h_total).to eq 3
    expect(result.last_24h_failed).to eq 0
  end

  it 'warns when some SMS failed' do
    3.times { sms }
    sms(status: 'Provider Error')

    expect(result.state).to eq :warning
    expect(result.last_24h_failed).to eq 1
    expect(result.last_failure_at).to be_within(1.second).of(now - 1.hour)
  end

  it 'is in error when half of the SMS or more failed' do
    sms
    sms(status: 'Sending Error')

    expect(result.state).to eq :error
  end

  it 'warns when no SMS was sent in the last 24 hours' do
    sms(at: now - 3.days)

    expect(result.state).to eq :warning
    expect(result.last_24h_total).to eq 0
    expect(result.days.map(&:total)).to eq [1]
  end

  it 'ignores what is older than the window' do
    sms(status: 'Sending Error', at: now - 8.days)
    sms

    expect(result.days.sum(&:total)).to eq 1
    expect(result.last_failure_at).to be_nil
  end

  it 'counts per day (Paris time), provider and type' do
    sms(at: Time.zone.parse('2026-12-03 23:30'))
    sms(at: Time.zone.parse('2026-12-04 00:30'), type: 'regenerate', provider: 'Nexmo', status: 'Sending Error')

    expect(result.days.map { |d| [d.date, d.total, d.failed] }).to eq [[Date.new(2026, 12, 4), 1, 1], [Date.new(2026, 12, 3), 1, 0]]
    expect(result.lines.first).to have_attributes(provider: 'Nexmo', sms_type: 'regenerate', total: 1, failed: 1)
  end

  it 'is idle, and says so, when the provider does not send real SMS' do
    ENV['SMS_PROVIDER'] = 'logs'
    sms(provider: 'logs')

    expect(result.state).to eq :idle
    expect(result.config_warning).to include('logs')
  end

  it 'does not expose phone numbers' do
    sms

    expect(result.to_h.to_s).not_to include('+33600000000')
  end
end
