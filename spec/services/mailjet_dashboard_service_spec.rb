require 'rails_helper'

describe MailjetDashboardService do
  let(:api) { 'https://api.mailjet.com/v3/REST' }
  let(:now) { Time.zone.parse('2026-12-04 12:30:00 UTC') }

  def message(id, status, at)
    { 'ID' => id, 'Status' => status, 'ArrivedAt' => at }
  end

  def stub_campaigns(campaigns)
    data = campaigns.map { |id, name| { 'ID' => id, 'CustomValue' => name } }
    stub_request(:get, "#{api}/campaign").with(query: hash_including('IsDeleted' => 'false'))
      .to_return(body: { 'Data' => data }.to_json)
  end

  # pages: the messages of each page of the campaign, in order (the API answers
  # an empty page after the last one)
  def stub_messages(campaign_id, *pages)
    5.times do |page|
      stub_request(:get, "#{api}/message")
        .with(query: hash_including('CampaignID' => campaign_id.to_s, 'Offset' => (page * 1000).to_s, 'Limit' => '1000'))
        .to_return(body: { 'Data' => pages[page] || [] }.to_json)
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
        stub_campaigns(10 => 'papotages_invitation_j7', 11 => 'welcome', 12 => 'no_message_in_the_period')
        stub_messages(10, [
          message(1, 'sent', '2026-12-03T12:00:10Z'),
          message(2, 'blocked', '2026-12-04T12:00:17Z'),
          message(3, 'blocked', '2026-12-04T12:00:18Z')
        ])
        stub_messages(11, [message(4, 'opened', '2026-12-04T09:00:00Z'), message(5, 'sent', '2026-12-04T09:00:01Z')])
        stub_messages(12, [])
        stub_request(:get, "#{api}/messagehistory/3").to_return(body: { 'Data' => [{
          'EventType' => 'blocked',
          'State' => 'error in template language',
          'Comment' => '"Text/Plain : A template language occurred: Variable or function not defined (outing.address).","Text/HTML : same"'
        }] }.to_json)
      end

      it 'has one row per campaign that sent something, failing campaigns first' do
        expect(result.rows.map(&:name)).to eq %w(papotages_invitation_j7 welcome)
        expect(result.truncated).to eq false
      end

      it 'flags the campaign whose last run failed, with the reason given by Mailjet' do
        row = result.rows.first

        expect(row.state).to eq :error
        expect([row.total, row.delivered, row.failed]).to eq [3, 1, 2]
        expect([row.last_run_total, row.last_run_failed]).to eq [2, 2]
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
        stub_messages(10, [message(1, 'sent', '2026-12-04T09:00:00Z')])
      end

      it 'does not read them' do
        expect(result.rows.map(&:name)).to eq ['welcome']
        expect(a_request(:get, "#{api}/message").with(query: hash_including('CampaignID' => '11'))).not_to have_been_made
      end
    end

    context 'when only a past run failed' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [message(1, 'blocked', '2026-12-01T12:00:00Z'), message(2, 'sent', '2026-12-04T12:00:00Z')])
        stub_request(:get, "#{api}/messagehistory/1").to_return(body: { 'Data' => [] }.to_json)
      end

      it 'is ok, but still counts the failure' do
        row = result.rows.first

        expect(row.state).to eq :ok
        expect(row.failed).to eq 1
      end
    end

    context 'when a run partly failed' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [
          message(1, 'sent', '2026-12-04T12:00:00Z'),
          message(2, 'sent', '2026-12-04T12:00:01Z'),
          message(3, 'hardbounced', '2026-12-04T12:00:02Z')
        ])
        stub_request(:get, "#{api}/messagehistory/3").to_return(body: { 'Data' => [] }.to_json)
      end

      it { expect(result.rows.first.state).to eq :warning }
    end

    context 'when a campaign has more messages than a page' do
      before do
        stub_campaigns(10 => 'planning_hebdo')
        full_page = ->(from) { Array.new(1000) { |i| message(from + i, 'sent', '2026-12-04T12:00:00Z') } }
        stub_messages(10, full_page.call(1), [message(2000, 'sent', '2026-12-04T11:00:00Z')])
      end

      it 'reads the following pages' do
        row = result.rows.first

        expect(row.total).to eq 1001
        expect(row.truncated).to eq false
      end
    end

    context 'when a campaign has more messages than the pages read' do
      before do
        stub_campaigns(10 => 'planning_hebdo')
        stub_messages(10, *Array.new(5) { |p| Array.new(1000) { |i| message(p * 1000 + i, 'sent', '2026-12-04T12:00:00Z') } })
      end

      it 'flags the row and the result as truncated' do
        expect(result.rows.first.total).to eq 5000
        expect(result.rows.first.truncated).to eq true
        expect(result.truncated).to eq true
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
