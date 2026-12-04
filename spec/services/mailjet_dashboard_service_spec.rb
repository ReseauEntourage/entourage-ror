require 'rails_helper'

describe MailjetDashboardService do
  let(:api) { 'https://api.mailjet.com/v3/REST' }
  let(:now) { Time.zone.parse('2026-12-04 12:30:00 UTC') }

  def counters(at, sent: 0, blocked: 0, hardbounced: 0, deferred: 0)
    {
      'Timeslice' => at, 'Total' => sent + blocked + hardbounced + deferred,
      'MessageSentCount' => sent, 'MessageBlockedCount' => blocked,
      'MessageHardBouncedCount' => hardbounced, 'MessageDeferredCount' => deferred
    }
  end

  def stub_campaigns(campaigns)
    data = campaigns.map { |id, name| { 'ID' => id, 'CustomValue' => name } }
    stub_request(:get, "#{api}/campaign").with(query: hash_including('IsDeleted' => 'false'))
      .to_return(body: { 'Data' => data }.to_json)
  end

  # days: daily counters over the period, hours: hourly counters of the last days
  def stub_counters(campaign_id, days:, hours: [])
    { 'Day' => days, 'Hour' => hours }.each do |resolution, data|
      stub_request(:get, "#{api}/statcounters")
        .with(query: hash_including('SourceId' => campaign_id.to_s, 'CounterResolution' => resolution, 'CounterSource' => 'Campaign'))
        .to_return(body: { 'Data' => data }.to_json)
    end
  end

  before do
    stub_const('ENV', ENV.to_hash.merge('MAILJET_API_KEY' => 'k', 'MAILJET_SECRET_KEY' => 's'))
    Rails.cache.clear
  end

  around { |example| Timecop.freeze(now) { example.run } }

  describe '.call' do
    subject(:result) { described_class.call(days: 3) }

    context 'when the last run of a campaign was blocked by a template error' do
      before do
        stub_campaigns(10 => 'papotages_invitation_j7', 11 => 'welcome', 12 => 'no_activity_in_the_period')
        stub_counters(10,
          days: [counters('2026-12-03T00:00:00Z', sent: 1), counters('2026-12-04T00:00:00Z', blocked: 30)],
          hours: [counters('2026-12-03T12:00:00Z', sent: 1), counters('2026-12-04T12:00:00Z', blocked: 30)])
        stub_counters(11, days: [counters('2026-12-04T00:00:00Z', sent: 2)], hours: [counters('2026-12-04T09:00:00Z', sent: 2)])
        stub_counters(12, days: [])
        stub_request(:get, "#{api}/message")
          .with(query: hash_including('CampaignID' => '10', 'MessageStatus' => 'blocked', 'Limit' => '1'))
          .to_return(body: { 'Data' => [{ 'ID' => 3, 'ArrivedAt' => '2026-12-04T12:00:18Z' }] }.to_json)
        stub_request(:get, "#{api}/messagehistory/3").to_return(body: { 'Data' => [{
          'EventType' => 'blocked',
          'State' => 'error in template language',
          'Comment' => '"Text/Plain : A template language occurred: Variable or function not defined (outing.address).","Text/HTML : same"'
        }] }.to_json)
      end

      it 'has one row per campaign that sent something, failing campaigns first' do
        expect(result.rows.map(&:name)).to eq %w(papotages_invitation_j7 welcome)
      end

      it 'flags the campaign whose last run failed, with the reason given by Mailjet' do
        row = result.rows.first

        expect(row.state).to eq :error
        expect([row.total, row.delivered, row.failed]).to eq [31, 1, 30]
        expect([row.last_run_total, row.last_run_failed]).to eq [30, 30]
        expect(row.last_sent_at).to eq Time.zone.parse('2026-12-04T12:00:00Z')
        expect(row.last_failure_at).to eq Time.zone.parse('2026-12-04T12:00:18Z')
        expect(row.last_failure_reason).to eq 'error in template language: A template language occurred: Variable or function not defined (outing.address).'
      end

      it 'keeps a campaign without any failure as ok' do
        row = result.rows.last

        expect(row.state).to eq :ok
        expect([row.total, row.delivered, row.failed]).to eq [2, 2, 0]
        expect(row.last_failure_reason).to be_nil
      end
    end

    context 'when the campaigns include the newsletters and workflows managed in Mailjet' do
      before do
        stub_campaigns(10 => 'welcome', 11 => 'mj.nl=5876614', 12 => 'wf190570-b8-04 - NT - OB - Leads 2026')
        stub_counters(10, days: [counters('2026-12-04T00:00:00Z', sent: 1)], hours: [counters('2026-12-04T09:00:00Z', sent: 1)])
      end

      it 'does not read them' do
        expect(result.rows.map(&:name)).to eq ['welcome']
        expect(a_request(:get, "#{api}/statcounters").with(query: hash_including('SourceId' => '11'))).not_to have_been_made
      end
    end

    context 'when only a past run failed' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_counters(10,
          days: [counters('2026-12-01T00:00:00Z', blocked: 1), counters('2026-12-04T00:00:00Z', sent: 5)],
          hours: [counters('2026-12-04T12:00:00Z', sent: 5)])
        stub_request(:get, "#{api}/message").with(query: hash_including('CampaignID' => '10')).to_return(body: { 'Data' => [] }.to_json)
      end

      it 'is ok, but still counts the failure' do
        row = result.rows.first

        expect(row.state).to eq :ok
        expect(row.failed).to eq 1
        expect(row.last_failure_reason).to be_nil
      end
    end

    context 'when a run partly failed' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_counters(10, days: [counters('2026-12-04T00:00:00Z', sent: 2, hardbounced: 1)], hours: [counters('2026-12-04T12:00:00Z', sent: 2, hardbounced: 1)])
        stub_request(:get, "#{api}/message")
          .with(query: hash_including('CampaignID' => '10', 'MessageStatus' => 'hardbounced'))
          .to_return(body: { 'Data' => [{ 'ID' => 3, 'ArrivedAt' => '2026-12-04T12:00:02Z' }] }.to_json)
        stub_request(:get, "#{api}/messagehistory/3").to_return(body: { 'Data' => [{ 'EventType' => 'bounce', 'State' => 'user unknown', 'Comment' => '' }] }.to_json)
      end

      it 'is a warning, with the reason of the bounce' do
        row = result.rows.first

        expect(row.state).to eq :warning
        expect(row.last_failure_reason).to eq 'user unknown'
      end
    end

    context 'when a campaign has not sent anything for days (weekly campaign)' do
      before do
        stub_campaigns(10 => 'planning_hebdo')
        stub_counters(10, days: [counters('2026-12-01T00:00:00Z', sent: 90, blocked: 10)], hours: [])
        stub_request(:get, "#{api}/message").with(query: hash_including('CampaignID' => '10')).to_return(body: { 'Data' => [] }.to_json)
      end

      it 'reads its last run from the last day' do
        row = result.rows.first

        expect([row.last_run_total, row.last_run_failed]).to eq [100, 10]
        expect(row.last_sent_at).to eq Time.zone.parse('2026-12-01T00:00:00Z')
      end
    end

    context 'when the Mailjet API answers with an error' do
      before { stub_request(:get, "#{api}/campaign").with(query: hash_including({})).to_return(status: 401, body: '{}') }

      it { expect { result }.to raise_error(MailjetDashboardService::Error, 'Mailjet 401') }
    end

    context 'when the Mailjet keys are missing' do
      before { stub_const('ENV', ENV.to_hash.merge('MAILJET_API_KEY' => '')) }

      it { expect { result }.to raise_error(MailjetDashboardService::Error, /manquantes/) }
    end
  end

  describe '.marketing?' do
    it { expect(described_class.marketing?('mj.nl=5876614')).to eq true }
    it { expect(described_class.marketing?('wf190570-b8-04 - NT - OB - Leads 2026')).to eq true }
    it { expect(described_class.marketing?('papotages_invitation_j7')).to eq false }
  end
end
