require 'rails_helper'

describe MailjetDashboardService do
  let(:api) { 'https://api.mailjet.com/v3/REST' }

  def message(id, status, at)
    { 'ID' => id, 'Status' => status, 'ArrivedAt' => at }
  end

  def stub_campaigns(campaigns)
    data = campaigns.map { |id, name| { 'ID' => id, 'CustomValue' => name } }
    stub_request(:get, "#{api}/campaign").with(query: hash_including('IsDeleted' => 'false'))
      .to_return(body: { 'Data' => data }.to_json)
  end

  def stub_messages(campaign_id, messages)
    stub_request(:get, "#{api}/message")
      .with(query: hash_including('CampaignID' => campaign_id.to_s, 'Limit' => '100', 'Sort' => 'ArrivedAt DESC'))
      .to_return(body: { 'Data' => messages }.to_json)
  end

  def stub_history(message_id, events)
    stub_request(:get, "#{api}/messagehistory/#{message_id}").to_return(body: { 'Data' => events }.to_json)
  end

  before do
    stub_const('ENV', ENV.to_hash.merge('MAILJET_API_KEY' => 'k', 'MAILJET_SECRET_KEY' => 's'))
    Rails.cache.clear
  end

  describe '.call' do
    subject(:result) { described_class.call }

    context 'when the last run of a campaign was blocked by a template error' do
      before do
        stub_campaigns(10 => 'papotages_invitation_j7', 11 => 'welcome', 12 => 'no_message')
        # the API answers the most recent messages first
        stub_messages(10, [
          message(3, 'blocked', '2026-12-04T12:00:18Z'),
          message(2, 'blocked', '2026-12-04T12:00:17Z'),
          message(1, 'sent', '2026-12-03T12:00:10Z')
        ])
        stub_messages(11, [message(5, 'sent', '2026-12-04T09:00:01Z'), message(4, 'opened', '2026-12-04T09:00:00Z')])
        stub_messages(12, [])
        stub_history(3, [{
          'EventType' => 'blocked',
          'State' => 'error in template language',
          'Comment' => '"Text/Plain : A template language occurred: Variable or function not defined (outing.address).","Text/HTML : same"'
        }])
      end

      it 'has one row per campaign that sent something, failing campaigns first' do
        expect(result.rows.map(&:name)).to eq %w(papotages_invitation_j7 welcome)
      end

      it 'flags the campaign whose last run failed, with the reason given by Mailjet' do
        row = result.rows.first

        expect(row.state).to eq :error
        expect([row.total, row.delivered, row.failed]).to eq [3, 1, 2]
        expect([row.last_run_total, row.last_run_failed]).to eq [2, 2]
        expect(row.last_sent_at).to eq Time.zone.parse('2026-12-04T12:00:18Z')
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

    context 'when only an older run failed' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [message(2, 'sent', '2026-12-04T12:00:00Z'), message(1, 'blocked', '2026-12-01T12:00:00Z')])
        stub_history(1, [{ 'EventType' => 'blocked', 'State' => 'preblocked', 'Comment' => '' }])
      end

      it 'is ok, but still counts the failure and gives its reason' do
        row = result.rows.first

        expect(row.state).to eq :ok
        expect(row.failed).to eq 1
        expect(row.last_failure_reason).to eq 'preblocked'
      end
    end

    context 'when a run partly failed' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [
          message(3, 'hardbounced', '2026-12-04T12:00:02Z'),
          message(2, 'sent', '2026-12-04T12:00:01Z'),
          message(1, 'sent', '2026-12-04T12:00:00Z')
        ])
        stub_history(3, [{ 'EventType' => 'bounce', 'State' => 'user unknown', 'Comment' => '' }])
      end

      it 'is a warning, with the reason of the bounce' do
        row = result.rows.first

        expect(row.state).to eq :warning
        expect(row.last_failure_reason).to eq 'user unknown'
      end
    end

    context 'when some messages are still pending' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [message(2, 'queued', '2026-12-04T12:00:01Z'), message(1, 'sent', '2026-12-04T12:00:00Z')])
      end

      it { expect(result.rows.first).to have_attributes(total: 2, delivered: 1, failed: 0, pending: 1) }
    end

    context 'when the reason of a failure can not be read' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [message(1, 'blocked', '2026-12-04T12:00:00Z')])
        stub_request(:get, "#{api}/messagehistory/1").to_return(status: 500, body: '{}')
      end

      it { expect(result.rows.first.last_failure_reason).to eq 'raison indisponible (Mailjet 500)' }
    end

    context 'when the result is cached' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [message(1, 'sent', '2026-12-04T12:00:00Z')])
      end

      it 'calls Mailjet once, until a refresh is requested' do
        described_class.call
        described_class.call
        expect(a_request(:get, "#{api}/message").with(query: hash_including({}))).to have_been_made.once

        described_class.call(refresh: true)
        expect(a_request(:get, "#{api}/message").with(query: hash_including({}))).to have_been_made.twice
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
