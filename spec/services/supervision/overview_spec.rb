require 'rails_helper'

describe Supervision::Overview do
  let(:now) { Time.current }

  before do
    $redis.flushdb
    allow(Sidekiq::Queue).to receive(:new).with('translation').and_return(double(size: 0, latency: 0))
  end

  around do |example|
    previous = ENV['SMS_PROVIDER']
    ENV['SMS_PROVIDER'] = 'AWS'
    example.run
    ENV['SMS_PROVIDER'] = previous
  end

  def issue(result, label)
    result.issues.find { |i| i.label == label }
  end

  describe '#call' do
    subject(:result) { described_class.new.call }

    it 'analyzes every source, and says when the emails have no snapshot yet' do
      expect(result.sources.map(&:key)).to eq %i(emails sms push openai translations salesforce activity requests database)
      expect(result.sources.find { |s| s.key == :emails }).to have_attributes(status: :missing)
      expect(result.sources.reject { |s| s.key == :emails }.map(&:status).uniq).to eq [:analyzed]
      expect(result.sources.map(&:ms)).to all(be_a(Integer))
    end

    it 'reports nothing for the sources that are fine, or that have nothing to say' do
      expect(result.issues.map(&:source)).not_to include('Emails', 'OpenAI', 'Salesforce', 'Base de données')
    end

    it 'words an SMS failure' do
      SmsDelivery.create!(phone_number: '+33600000000', status: 'Sending Error', sms_type: 'welcome', provider: 'AWS', created_at: 1.hour.ago)

      expect(issue(result, 'SMS')).to have_attributes(state: :error, source: 'SMS', path: Rails.application.routes.url_helpers.admin_supervision_sms_path)
      expect(issue(result, 'SMS').detail).to include('1 échec(s) sur 1 SMS')
    end

    it 'words stuck push notifications' do
      Rpush::Notification.insert_all([{ type: 'Rpush::Fcm::Notification', app_id: 1, created_at: 2.hours.ago, updated_at: 2.hours.ago }])

      expect(issue(result, 'Notifications bloquées')).to have_attributes(state: :error, source: 'Push')
      expect(issue(result, 'Notifications bloquées').detail).to include('Rpush ne les envoie plus')
    end

    it 'words the failures of the platform, not those of the devices' do
      3.times { Rpush::Notification.insert_all([{ type: 'Rpush::Fcm::Notification', app_id: 1, delivered: true, delivered_at: 1.hour.ago, created_at: 1.hour.ago, updated_at: 1.hour.ago }]) }
      Rpush::Notification.insert_all([{ type: 'Rpush::Fcm::Notification', app_id: 1, failed: true, error_code: 401, error_description: 'Unauthorized', created_at: 1.hour.ago, updated_at: 1.hour.ago }])
      Rpush::Notification.insert_all([{ type: 'Rpush::Fcm::Notification', app_id: 1, failed: true, error_code: 404, error_description: 'UNREGISTERED', created_at: 1.hour.ago, updated_at: 1.hour.ago }])

      expect(issue(result, 'Push').detail).to include('1 échec(s) sur 5', '401 Unauthorized')
    end

    it 'words an OpenAI module that does not work, with its cause' do
      OpenaiRequest.insert_all([{ instance_type: 'Entourage', instance_id: 1, module_type: 'matching', status: 'error', error: 'No assistant found', run_ends_at: now, created_at: now, updated_at: now }])

      expect(issue(result, 'OpenAI, module matching')).to have_attributes(state: :error)
      expect(issue(result, 'OpenAI, module matching').detail).to include('1 échec(s)', 'jamais', 'No assistant found')
    end

    it 'words the translations that are empty' do
      2.times do
        message = create(:chat_message, content: 'Bonjour')
        Translation.where(instance: message).delete_all
        Translation.create!(instance: message, from_lang: 'fr', fr: { 'content' => 'Bonjour' })
      end

      expect(issue(result, 'Traductions')).to have_attributes(state: :error)
      expect(issue(result, 'Traductions').detail).to include('2 traduction(s) totalement vide(s) sur les 2 dernières')
    end

    it 'words the Salesforce records that are not synchronized, and why' do
      SalesforceSyncFailure.record!('User', 12, 'upsert', Restforce::ResponseError.new('INVALID_FIELD: no such column'))

      expect(issue(result, 'Synchronisation Salesforce')).to have_attributes(state: :warning)
      expect(issue(result, 'Synchronisation Salesforce').detail).to include('1 enregistrement(s)', 'INVALID_FIELD')
    end

    it 'words an activity that dropped' do
      yesterday = Time.zone.yesterday
      (1..4).each { |week| 10.times { create(:public_user, created_at: (yesterday - 7 * week).in_time_zone.change(hour: 12)) } }

      expect(issue(result, 'Activité : inscriptions')).to have_attributes(state: :error)
      expect(issue(result, 'Activité : inscriptions').detail).to include('hier 0 pour 10.0')
    end

    it 'words a database check that is not green' do
      ActiveRecord::Base.connection.execute('CREATE SEQUENCE overview_spec_seq AS integer MAXVALUE 100')
      ActiveRecord::Base.connection.execute("SELECT setval('overview_spec_seq', 90)")

      expect(issue(result, "Base de données : séquences d'identifiants proches de leur limite")).to have_attributes(state: :error, source: 'Base de données')
    end

    it 'words the campaigns whose last send failed, from the daily snapshot of the emails' do
      row = MailjetDashboardService::Row.new(
        name: 'papotages_invitation_j7', total: 10, delivered: 0, failed: 10, pending: 0, last_sent_at: 1.hour.ago,
        last_run_total: 10, last_run_failed: 10, last_failure_reason: 'error in template language'
      )
      healthy = MailjetDashboardService::Row.new(name: 'welcome', total: 2, delivered: 2, failed: 0, pending: 0, last_sent_at: 1.hour.ago, last_run_total: 2, last_run_failed: 0)
      MailjetDashboardService.write_snapshot(MailjetDashboardService::Result.new(rows: [healthy, row], fetched_at: Time.zone.now))

      expect(result.issues.select { |i| i.source == 'Emails' }.map(&:label)).to eq ['Campagne papotages_invitation_j7']
      expect(issue(result, 'Campagne papotages_invitation_j7').detail).to include('10 échec(s) sur 10', 'error in template language')
      expect(result.sources.find { |s| s.key == :emails }.status).to eq :analyzed
    end

    it 'words a silent campaign as a warning, and leaves the campaigns outside the registry to the emails page' do
      silent = MailjetDashboardService::Row.new(
        name: 'welcome', total: 2, delivered: 2, failed: 0, pending: 0, last_sent_at: 5.days.ago,
        last_run_total: 2, last_run_failed: 0, silent: true, silence_after: 3.days.to_i
      )
      never = MailjetDashboardService::Row.new(
        name: 'first_steps_papotages_invitation', total: 0, delivered: 0, failed: 0, pending: 0, last_sent_at: nil,
        last_run_total: 0, last_run_failed: 0, silent: true, silence_after: 14.days.to_i
      )
      unknown = MailjetDashboardService::Row.new(
        name: 'mystery', total: 2, delivered: 0, failed: 2, pending: 0, last_sent_at: 1.hour.ago,
        last_run_total: 2, last_run_failed: 2, unregistered: true
      )
      MailjetDashboardService.write_snapshot(MailjetDashboardService::Result.new(rows: [silent, never, unknown], fetched_at: Time.zone.now))

      expect(result.issues.select { |i| i.source == 'Emails' }.map(&:label)).to eq [
        'Campagne welcome : aucun envoi récent', 'Campagne first_steps_papotages_invitation : aucun envoi récent'
      ]
      expect(issue(result, 'Campagne welcome : aucun envoi récent')).to have_attributes(state: :warning)
      expect(issue(result, 'Campagne welcome : aucun envoi récent').detail).to include('attendu au moins tous les 3 jours')
      expect(issue(result, 'Campagne first_steps_papotages_invitation : aucun envoi récent').detail).to start_with('Jamais envoyée')
    end

    it 'puts the errors before the warnings' do
      SalesforceSyncFailure.record!('User', 12, 'upsert', StandardError.new('boom')) # warning
      SmsDelivery.create!(phone_number: '+33600000000', status: 'Sending Error', sms_type: 'welcome', provider: 'AWS', created_at: 1.hour.ago) # error

      states = result.issues.map(&:state)
      expect(states).to eq states.sort_by { |s| s == :error ? 0 : 1 }
      expect(result.issues.first.state).to eq :error
    end

    it 'treats a source that can not be analyzed as an issue, and still analyzes the others' do
      allow(Supervision::SmsDashboard).to receive(:call).and_raise(Supervision::Error, 'analyse abandonnée : une requête a dépassé 8s')
      allow(Supervision::PushDashboard).to receive(:call).and_raise(NoMethodError, 'boom')
      SalesforceSyncFailure.record!('User', 12, 'upsert', StandardError.new('boom'))

      expect(issue(result, 'Analyse impossible')).to have_attributes(state: :warning)
      expect(result.issues.select { |i| i.label == 'Analyse impossible' }.map(&:source)).to eq %w(SMS Push)
      expect(result.issues.find { |i| i.source == 'SMS' }.detail).to include('dépassé 8s')
      expect(result.issues.find { |i| i.source == 'Push' }.detail).to include('NoMethodError')
      expect(result.sources.select { |s| s.status == :failed }.map(&:key)).to eq %i(sms push)
      expect(issue(result, 'Synchronisation Salesforce')).to be_present
    end

    it 'does not expose personal data' do
      SmsDelivery.create!(phone_number: '+33612345678', status: 'Sending Error', sms_type: 'welcome', provider: 'AWS', created_at: 1.hour.ago)

      expect(result.to_json).not_to include('+33612345678')
    end
  end

  describe '.call' do
    it 'keeps the result for a while, and shares it' do
      first = described_class.call

      expect(Supervision::SmsDashboard).not_to receive(:call)
      second = described_class.call

      expect(second.fetched_at).to be_within(1.second).of(first.fetched_at)
      expect(second.sources.map(&:key)).to eq first.sources.map(&:key)
    end

    it 'gives back what was stored, with its states and paths' do
      SalesforceSyncFailure.record!('User', 12, 'upsert', StandardError.new('boom'))
      described_class.call

      stored = described_class.read_snapshot

      expect(stored.issues.map(&:state)).to all(be_a(Symbol))
      expect(stored.issues.find { |i| i.source == 'Salesforce' }.path).to eq Rails.application.routes.url_helpers.admin_supervision_salesforce_path
      expect(stored.warnings).to be >= 1
    end

    it 'recomputes when the snapshot is too old, or when asked' do
      described_class.call

      travel_to = Time.zone.now + described_class::CACHE_TTL + 1.minute
      allow(Time.zone).to receive(:now).and_return(travel_to)
      expect(Supervision::SmsDashboard).to receive(:call).and_call_original
      described_class.call
      allow(Time.zone).to receive(:now).and_call_original

      expect(Supervision::SmsDashboard).to receive(:call).and_call_original
      described_class.call(refresh: true)
    end

    it 'still answers when Redis is down' do
      allow($redis).to receive(:get).and_raise(Redis::CannotConnectError)
      allow($redis).to receive(:set).and_raise(Redis::CannotConnectError)

      expect(described_class.call.sources.size).to eq 9
    end

    it 'ignores a snapshot it can not read' do
      $redis.set(described_class::CACHE_KEY, '{not json')

      expect(described_class.read_snapshot).to be_nil
      expect(described_class.call.sources.size).to eq 9
    end
  end
end
