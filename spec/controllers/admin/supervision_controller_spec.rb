require 'rails_helper'
include AuthHelper

describe Admin::SupervisionController do
  render_views

  pages = %i(overview history sms push openai translations salesforce activity requests database)

  context 'without a super admin' do
    it 'refuses everyone else' do
      pages.each do |page|
        get page

        expect(response).not_to have_http_status(:ok), "#{page} is open to anyone"
      end
    end

    it 'refuses a simple admin' do
      admin_basic_login

      get :sms

      expect(response).not_to have_http_status(:ok)
    end
  end

  context 'as a super admin' do
    let!(:super_admin) { super_admin_basic_login }

    before do
      $redis.flushdb
      allow(Sidekiq::Queue).to receive(:new).with('translation').and_return(double(size: 0, latency: 0))
    end

    it 'renders every page, empty, with the navigation' do
      pages.each do |page|
        get page

        expect(response).to have_http_status(:ok), "#{page}: #{response.status}"
        expect(response.body).to include('Emails', admin_super_admin_emails_path), page.to_s
        expect(assigns(:error)).to be_nil, "#{page}: #{assigns(:error)}"
      end
    end

    it 'shows an analysis that failed, instead of a server error' do
      allow(Supervision::SmsDashboard).to receive(:call).and_raise(Supervision::Error, 'analyse abandonnée : une requête a dépassé 30s')

      get :sms

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('Le dernier calcul', 'analyse abandonnée')
    end

    describe 'the snapshots' do
      it 'shows a page from its snapshot, without computing anything' do
        Supervision::Snapshot.compute(:sms)
        expect(Supervision::SmsDashboard).not_to receive(:call)

        get :sms

        expect(response.body).to include('Relevé du', 'toutes les heures', 'Recalculer')
        expect(response.body).not_to include('window.location.reload')
      end

      context 'when the computation has not run yet' do
        around { |example| Sidekiq::Testing.fake! { example.run } }

        before { SupervisionRefreshJob.clear }

        it 'asks for it, says so and reloads until it is there' do
          get :push

          expect(response).to have_http_status(:ok)
          expect(SupervisionRefreshJob.jobs.map { |job| job['args'] }).to eq [['push']]
          expect(response.body).to include('Pas encore de relevé', 'Calcul en cours', 'window.location.reload')
        end

        it 'says when the workers do not run it' do
          $redis.set(format(Supervision::Snapshot::PENDING_KEY, :push), 5.minutes.ago.to_i)

          get :push

          expect(response.body).to include("n'a toujours pas tourné", 'Sidekiq')
          expect(response.body).not_to include('window.location.reload')
        end

        it 'asks for every missing analysis from the synthesis, which shows at once' do
          get :overview

          expect(response).to have_http_status(:ok)
          expect(SupervisionRefreshJob.jobs.size).to eq Supervision::Snapshot.keys.size
          expect(response.body).to include('Pas encore de relevé', 'calcul en cours', 'window.location.reload')
        end
      end
    end

    describe 'overview' do
      it 'lists what needs an action, with a link to the page that details it' do
        ENV['SMS_PROVIDER'] = 'AWS'
        SmsDelivery.create!(phone_number: '+33612345678', status: 'Sending Error', sms_type: 'welcome', provider: 'AWS', created_at: 1.hour.ago)

        get :overview

        expect(response.body).to include('Synthèse', 'Anomalie', 'label-danger', admin_supervision_sms_path, 'Durée du calcul')
        expect(response.body).not_to include('+33612345678')
      ensure
        ENV.delete('SMS_PROVIDER')
      end

      it 'says when there is nothing to report' do
        allow(Supervision::Overview).to receive(:call).and_return(
          Supervision::Overview::Result.new(issues: [], sources: [], fetched_at: Time.zone.now)
        )

        get :overview

        expect(response.body).to include('Rien à signaler')
      end

      it 'lists the snapshots, with their time, duration and state' do
        sources = [
          Supervision::Overview::Source.new(key: :emails, title: 'Emails', path: '/x', status: :missing, message: 'Aucun relevé', cadence: 'une fois par jour'),
          Supervision::Overview::Source.new(key: :sms, title: 'SMS', path: '/y', status: :stale, computed_at: 5.hours.ago, ms: 1234, cadence: 'toutes les heures')
        ]
        allow(Supervision::Overview).to receive(:call).and_return(
          Supervision::Overview::Result.new(issues: [], sources: sources, fetched_at: Time.zone.now)
        )

        get :overview

        expect(response.body).to include('Relevés', 'absent', 'Aucun relevé', 'ancien', '1.2 s', 'toutes les heures')
      end

      it 'asks for every analysis on demand, then shows the synthesis' do
        Supervision::Snapshot.keys.each { |key| expect(Supervision::Snapshot).to receive(:request).with(key) }

        post :refresh

        expect(response).to redirect_to(admin_supervision_overview_path)
      end

      it 'asks for one analysis on demand, then shows its page' do
        expect(Supervision::Snapshot).to receive(:request).with(:database).once

        post :refresh, params: { source: 'database' }

        expect(response).to redirect_to(admin_supervision_database_path)
      end
    end

    describe 'history' do
      before do
        SupervisionMeasure.insert_all([
          { source: 'push', metric: 'failure_rate', day: Time.zone.today - 2, value: 3, measured_at: Time.zone.now },
          { source: 'push', metric: 'failure_rate', day: Time.zone.today - 1, value: 12.5, measured_at: Time.zone.now }
        ])
      end

      it 'shows the evolution of the indicators at the bottom of their page' do
        get :push

        expect(response.body).to include('Évolution jour par jour', 'Échecs hors appareil (24 h)', '12,5 %', '<svg', 'Mesuré depuis le')
      end

      it 'shows the evolution of the indicators of every page on its tab, with a link to each page' do
        get :history

        expect(response.body).to include('Historique', 'Échecs hors appareil (24 h)', '12,5 %', admin_supervision_push_path, admin_super_admin_emails_path)
        expect(response.body).to include('Pas encore de mesure') # the other pages
      end

      it 'shows the indicators of the page hour by hour on demand, with a switch back to the days' do
        hour = Time.zone.now.beginning_of_hour
        SupervisionHourlyMeasure.insert_all([
          { source: 'push', metric: 'queue', hour: hour - 1.hour, value: 1_234, measured_at: Time.zone.now },
          { source: 'push', metric: 'queue', hour: hour, value: 12, measured_at: Time.zone.now }
        ])

        get :push, params: { historique: 'heure' }

        expect(response.body).to include('Évolution heure par heure', 'Valeurs heure par heure', '1 234', '72 dernières heures', 'Par jour')
        expect(response.body).not_to include('Échecs hors appareil (24 h)') # over 24 hours: by day only
      end

      it 'keeps the other parameters of the page in the switch' do
        get :salesforce, params: { type: 'User' }

        expect(response.body).to include('/super_admin/supervision/salesforce?historique=heure&amp;type=User#historique')
      end

      it 'stays by day for a page without indicators by hour' do
        get :activity, params: { historique: 'heure' }

        expect(response.body).to include('Évolution jour par jour')
        expect(response.body).not_to include('Par heure')
      end

      it 'says when the history can not be read' do
        allow(SupervisionMeasure).to receive(:where).and_raise(ActiveRecord::StatementInvalid, 'relation does not exist')

        get :requests

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("L'historique n'a pas pu être lu")
      end
    end

    describe 'sms' do
      it 'shows the failures' do
        ENV['SMS_PROVIDER'] = 'AWS'
        SmsDelivery.create!(phone_number: '+33612345678', status: 'Sending Error', sms_type: 'welcome', provider: 'AWS')

        get :sms

        expect(response.body).to include('Anomalie', 'welcome', 'AWS')
        expect(response.body).not_to include('+33612345678')
      ensure
        ENV.delete('SMS_PROVIDER')
      end
    end

    describe 'push' do
      it 'warns that Rpush stopped' do
        Rpush::Notification.insert_all([{ type: 'Rpush::Fcm::Notification', app_id: 1, created_at: 2.hours.ago, updated_at: 2.hours.ago }])

        get :push

        expect(response.body).to include('le démon Rpush ne les envoie plus', 'label-danger')
      end
    end

    describe 'openai' do
      it 'shows the errors and the migration hint when nothing works' do
        OpenaiRequest.insert_all([{ instance_type: 'Entourage', instance_id: 1, module_type: 'matching', status: 'error', error: 'No assistant found', run_ends_at: Time.current, created_at: Time.current, updated_at: Time.current }])
        create(:openai_assistant, module_type: 'matching', api_key: 'sk-secret')

        get :openai

        expect(response.body).to include('No assistant found', 'API Responses', 'renseignée')
        expect(response.body).not_to include('sk-secret')
      end
    end

    describe 'translations' do
      it 'tests the service on demand, then shows the answer' do
        stub_request(:post, TranslationServices::GoogleClient::ENDPOINT.to_s)
          .to_return(status: 429, body: { error: { status: 'RESOURCE_EXHAUSTED', message: 'Quota exceeded' } }.to_json)

        with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { post :translations_probe }

        expect(response).to redirect_to(admin_supervision_translations_path)

        get :translations

        expect(response.body).to include('RESOURCE_EXHAUSTED', 'alert-danger')
      end
    end

    describe 'salesforce' do
      before do
        SalesforceSyncFailure.record!('User', create(:public_user).id, 'upsert', Restforce::ResponseError.new('INVALID_FIELD: no such column'))
        SalesforceSyncFailure.record!('Outing', 99_999, 'update', StandardError.new('boom'))
      end

      it 'lists what could not be synchronized and why' do
        get :salesforce

        expect(response.body).to include('INVALID_FIELD', 'boom', 'User (1)', 'Outing (1)', 'Restforce::ResponseError')
        expect(assigns(:failures).size).to eq 2
      end

      it 'filters by type' do
        get :salesforce, params: { type: 'Outing' }

        expect(assigns(:failures).map(&:record_type)).to eq ['Outing']
      end
    end

    describe 'requests' do
      it 'shows the measured endpoints' do
        30.times { Supervision::RequestTimings.record(controller: 'Admin::UsersController', action: 'index', duration: 120, status: 200) }
        Supervision::RequestTimings.flush!

        get :requests, params: { kind: 'admin' }

        expect(response.body).to include('Admin::UsersController#index', '≤ 200 ms')
      end
    end

    describe 'database' do
      it 'shows the diagnostics, and the slowest queries or why there are none' do
        get :database

        expect(response.body).to include('Connexions', 'Plus grosses tables', 'Requêtes les plus lentes')
      end
    end
  end

  describe 'the emails page' do
    it 'shares the navigation of the supervision pages' do
      super_admin_basic_login
      allow(MailjetDashboardService).to receive(:call).and_return(MailjetDashboardService::Result.new(rows: [], fetched_at: Time.zone.now))

      get :sms # same layout; the emails page itself is covered by SuperAdminController's spec

      expect(response.body).to include(admin_super_admin_emails_path)
    end
  end
end
