require 'rails_helper'

describe MailjetDashboardService do
  let(:api) { 'https://api.mailjet.com/v3/REST' }

  # Mailjet states: 1 user unknown, 14 preblocked, 17 bad or empty template, 18 error in template language
  def message(id, status, at, state_id = nil)
    { 'ID' => id, 'Status' => status, 'ArrivedAt' => at, 'StateID' => state_id }.compact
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

  def campaign(name, silence_after = nil)
    MailCampaigns::Campaign.new(name: name, trigger: 'test', silence_after: silence_after, templates: [])
  end

  # the registry of the examples (the real one is checked by mail_campaigns_spec.rb); without
  # it every campaign is unregistered, which still lists those that sent something recently
  let(:registry) { [] }

  before do
    stub_const('ENV', ENV.to_hash.merge('MAILJET_API_KEY' => 'k', 'MAILJET_SECRET_KEY' => 's'))
    stub_const('MailCampaigns::ACTIVE', registry)
    # the suite resets Timecop before each example: freeze in a before, not an around
    Timecop.freeze(Time.zone.parse('2026-12-09 08:00:00 UTC'))
    # $redis is the local Redis (not a fake): only remove our own key
    $redis.del(described_class::CACHE_KEY)
  end

  describe '.call' do
    subject(:result) { described_class.call }

    context 'when the last run of a campaign was blocked by a template error' do
      before do
        stub_campaigns(10 => 'papotages_invitation_j7', 11 => 'welcome', 12 => 'no_message')
        # the API answers the most recent messages first
        stub_messages(10, [
          message(3, 'blocked', '2026-12-04T12:00:18Z', 18),
          message(2, 'blocked', '2026-12-04T12:00:17Z', 18),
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
        stub_messages(10, [message(2, 'sent', '2026-12-04T12:00:00Z'), message(1, 'blocked', '2026-12-01T12:00:00Z', 17)])
        stub_history(1, [{ 'EventType' => 'blocked', 'State' => 'bad or empty template', 'Comment' => '' }])
      end

      it 'is ok, but still counts the failure and gives its reason' do
        row = result.rows.first

        expect(row.state).to eq :ok
        expect(row.failed).to eq 1
        expect(row.last_failure_reason).to eq 'bad or empty template'
      end
    end

    context 'when a run partly failed because of the template' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [
          message(3, 'blocked', '2026-12-04T12:00:02Z', 18),
          message(2, 'sent', '2026-12-04T12:00:01Z'),
          message(1, 'sent', '2026-12-04T12:00:00Z')
        ])
        stub_history(3, [{ 'EventType' => 'blocked', 'State' => 'error in template language', 'Comment' => '' }])
      end

      it 'is a warning, with the reason given by Mailjet' do
        row = result.rows.first

        expect(row.state).to eq :warning
        expect(row.last_failure_reason).to eq 'error in template language'
      end
    end

    context 'when the messages are refused because of their recipient' do
      before do
        stub_campaigns(10 => 'planning_hebdo')
        stub_messages(10, [
          message(5, 'blocked', '2026-12-04T12:00:04Z', 14),  # preblocked
          message(4, 'hardbounced', '2026-12-04T12:00:03Z', 1), # user unknown
          message(3, 'softbounced', '2026-12-04T12:00:02Z', 3), # quota exceeded
          message(2, 'blocked', '2026-12-04T12:00:01Z', 19),  # typofix
          message(1, 'sent', '2026-12-04T12:00:00Z')
        ])
      end

      it 'counts them apart, and leaves the campaign ok' do
        row = result.rows.first

        expect(row.state).to eq :ok
        expect(row).to have_attributes(total: 5, delivered: 1, failed: 0, rejected: 4, pending: 0, last_run_failed: 0)
        expect(row.last_failure_at).to be_nil
        expect(a_request(:get, %r{#{api}/messagehistory})).not_to have_been_made
      end
    end

    context 'when template errors come with refused recipients' do
      before do
        stub_campaigns(10 => 'planning_hebdo')
        stub_messages(10, [
          message(3, 'blocked', '2026-12-04T12:00:02Z', 14),
          message(2, 'blocked', '2026-12-04T12:00:01Z', 18),
          message(1, 'sent', '2026-12-04T12:00:00Z')
        ])
        stub_history(2, [{ 'EventType' => 'blocked', 'State' => 'error in template language', 'Comment' => '' }])
      end

      it 'counts only the template error as a failure of the run' do
        row = result.rows.first

        expect(row).to have_attributes(delivered: 1, failed: 1, rejected: 1, last_run_total: 3, last_run_failed: 1, last_failure_id: 2)
        expect(row.state).to eq :warning
      end
    end

    context 'when some messages are still pending' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [message(2, 'queued', '2026-12-04T12:00:01Z'), message(1, 'sent', '2026-12-04T12:00:00Z')])
      end

      it { expect(result.rows.first).to have_attributes(total: 2, delivered: 1, failed: 0, rejected: 0, pending: 1) }
    end

    context 'when the reason of a failure can not be read' do
      before do
        stub_campaigns(10 => 'welcome')
        stub_messages(10, [message(1, 'blocked', '2026-12-04T12:00:00Z', 18)])
        stub_request(:get, "#{api}/messagehistory/1").to_return(status: 500, body: '{}')
      end

      it { expect(result.rows.first.last_failure_reason).to eq 'raison indisponible (Mailjet 500)' }
    end

    describe 'daily snapshot' do
      let(:now) { Time.zone.parse('2026-12-04 07:00:00 UTC') }

      # (the suite resets Timecop before each example: freeze in a before, not an around)
      before do
        Timecop.freeze(now)
        stub_campaigns(10 => 'papotages_invitation_j7')
        stub_messages(10, [message(1, 'blocked', '2026-12-04T06:00:00Z', 18)])
        stub_history(1, [{ 'EventType' => 'blocked', 'State' => 'error in template language', 'Comment' => '' }])
      end

      def mailjet_calls
        a_request(:get, "#{api}/message").with(query: hash_including({}))
      end

      it 'is computed once a day, and stored with all its rows' do
        first = described_class.call
        second = Timecop.freeze(now + 23.hours) { described_class.call }

        expect(mailjet_calls).to have_been_made.once
        expect(second.fetched_at).to be_within(1.second).of(first.fetched_at)
        expect(second.rows.first).to have_attributes(
          name: 'papotages_invitation_j7', failed: 1, last_failure_reason: 'error in template language',
          last_sent_at: Time.zone.parse('2026-12-04T06:00:00Z')
        )
        expect(second.rows.first.state).to eq :error
      end

      it 'is recomputed once it is a day old' do
        described_class.call
        Timecop.freeze(now + 25.hours) { described_class.call }

        expect(mailjet_calls).to have_been_made.twice
      end

      it 'is recomputed on demand' do
        described_class.call
        described_class.call(refresh: true)

        expect(mailjet_calls).to have_been_made.twice
      end

      it 'stays in Redis longer than a day, for a late daily task' do
        described_class.call

        expect($redis.ttl(described_class::CACHE_KEY)).to be > 1.day.to_i
      end

      it 'is computed again when the stored snapshot is unreadable' do
        $redis.set(described_class::CACHE_KEY, 'not json')

        expect(described_class.call.rows.map(&:name)).to eq ['papotages_invitation_j7']
        expect(mailjet_calls).to have_been_made.once
      end

      it 'still answers when Redis is down' do
        allow($redis).to receive(:get).and_raise(Redis::CannotConnectError)
        allow($redis).to receive(:set).and_raise(Redis::CannotConnectError)

        expect(described_class.call.rows.map(&:name)).to eq ['papotages_invitation_j7']
      end
    end

    describe 'the registry of the campaigns' do
      let(:registry) do
        [campaign('welcome', 3.days), campaign('planning_hebdo', 8.days), campaign('badge_warning_voix_presente'), campaign('never_sent', 1.day)]
      end

      def row(name)
        result.rows.find { |r| r.name == name }
      end

      context 'when a tracked campaign has sent nothing for longer than its rhythm' do
        before do
          stub_campaigns(10 => 'welcome', 11 => 'planning_hebdo')
          stub_messages(10, [message(1, 'sent', '2026-12-04T09:00:00Z')]) # 4 days ago, expected every 3
          stub_messages(11, [message(2, 'sent', '2026-12-08T08:00:00Z')]) # 1 day ago, expected every 8
        end

        it 'is silent, with its rhythm' do
          expect(row('welcome')).to have_attributes(state: :silent, silent: true, silence_after: 3.days.to_i, unregistered: false)
        end

        it 'leaves a campaign that sent within its rhythm ok' do
          expect(row('planning_hebdo')).to have_attributes(state: :ok, silent: false, silence_after: 8.days.to_i)
        end
      end

      context 'when a tracked campaign has never sent anything' do
        before { stub_campaigns(10 => 'welcome') && stub_messages(10, [message(1, 'sent', '2026-12-09T07:00:00Z')]) }

        it 'has a row anyway: silent when it has a rhythm, ok when it has not' do
          expect(row('never_sent')).to have_attributes(state: :silent, last_sent_at: nil, total: 0, last_run_total: 0, silence_after: 1.day.to_i)
          expect(row('badge_warning_voix_presente')).to have_attributes(state: :ok, last_sent_at: nil, silence_after: nil)
        end
      end

      context 'when a campaign is silent and its last run was blocked by the template' do
        before do
          stub_campaigns(10 => 'welcome')
          stub_messages(10, [message(1, 'blocked', '2026-12-01T09:00:00Z', 18)])
          stub_history(1, [{ 'EventType' => 'blocked', 'State' => 'error in template language', 'Comment' => '' }])
        end

        it 'shows the failure first' do
          expect(row('welcome')).to have_attributes(state: :error, silent: true)
        end
      end

      context 'when a campaign is silent and only partly failed' do
        before do
          stub_campaigns(10 => 'welcome')
          stub_messages(10, [
            message(3, 'blocked', '2026-12-01T09:00:02Z', 18),
            message(2, 'sent', '2026-12-01T09:00:01Z'),
            message(1, 'sent', '2026-12-01T09:00:00Z')
          ])
          stub_history(3, [{ 'EventType' => 'blocked', 'State' => 'error in template language', 'Comment' => '' }])
        end

        it('keeps the failure before the silence') { expect(row('welcome').state).to eq :warning }
      end

      context 'when Mailjet lists a retired campaign' do
        before do
          stub_campaigns(10 => 'relance_j_20', 11 => 'onboarding_j_14', 12 => 'welcome')
          stub_messages(12, [message(1, 'sent', '2026-12-09T07:00:00Z')])
        end

        it 'ignores it, without even reading its messages' do
          expect(result.rows.map(&:name)).not_to include('relance_j_20', 'onboarding_j_14')
          expect(a_request(:get, "#{api}/message").with(query: hash_including('CampaignID' => '10'))).not_to have_been_made
          expect(a_request(:get, "#{api}/message").with(query: hash_including('CampaignID' => '11'))).not_to have_been_made
        end
      end

      context 'when Mailjet lists campaigns that are in no list' do
        before do
          stub_campaigns(10 => 'recent_unknown', 11 => 'old_unknown', 12 => 'empty_unknown')
          stub_messages(10, [message(1, 'sent', '2026-12-01T09:00:00Z')])
          stub_messages(11, [message(2, 'sent', '2026-10-01T09:00:00Z')]) # more than 30 days ago
          stub_messages(12, [])
        end

        it 'lists only those that sent something recently, as unregistered' do
          expect(result.rows.select(&:unregistered).map(&:name)).to eq ['recent_unknown']
          expect(row('recent_unknown')).to have_attributes(state: :ok, silent: false, silence_after: nil)
        end
      end

      context 'when a campaign exists twice in Mailjet under the same name' do
        before do
          stub_campaigns(10 => 'welcome', 11 => 'welcome')
          stub_messages(10, [message(1, 'sent', '2026-11-20T09:00:00Z')])
          stub_messages(11, [message(2, 'sent', '2026-12-09T07:00:00Z')])
        end

        it 'is one row, whose last send is the latest of both' do
          expect(result.rows.count { |r| r.name == 'welcome' }).to eq 1
          expect(row('welcome')).to have_attributes(total: 2, state: :ok, last_sent_at: Time.zone.parse('2026-12-09T07:00:00Z'))
        end
      end

      context 'when the snapshot is stored then read back' do
        before do
          stub_campaigns(10 => 'welcome', 11 => 'recent_unknown')
          stub_messages(10, [message(1, 'sent', '2026-12-04T09:00:00Z')])
          stub_messages(11, [message(2, 'sent', '2026-12-08T09:00:00Z')])
        end

        it 'keeps the silence and the registry flags' do
          described_class.call
          stored = described_class.call.rows

          expect(stored.find { |r| r.name == 'welcome' }).to have_attributes(state: :silent, silence_after: 3.days.to_i, unregistered: false)
          expect(stored.find { |r| r.name == 'recent_unknown' }).to have_attributes(unregistered: true)
          expect(stored.find { |r| r.name == 'never_sent' }).to have_attributes(state: :silent, last_sent_at: nil)
        end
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
