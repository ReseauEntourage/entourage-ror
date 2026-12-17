require 'rails_helper'
include AuthHelper

describe Admin::SuperAdminController do
  render_views

  describe 'GET #emails' do
    let(:row) do
      MailjetDashboardService::Row.new(
        name: 'welcome', total: 2, delivered: 2, failed: 0, rejected: 0, pending: 0, last_sent_at: Time.zone.now,
        last_run_total: 2, last_run_failed: 0
      )
    end
    let(:result) do
      MailjetDashboardService::Result.new(rows: [row], fetched_at: Time.zone.now)
    end

    context 'as a super admin' do
      let!(:super_admin) { super_admin_basic_login }

      before { allow(MailjetDashboardService).to receive(:call).and_return(result) }

      it 'lists the platform campaigns' do
        get :emails

        expect(response).to have_http_status(:ok)
        expect(assigns(:rows).map(&:name)).to eq ['welcome']
        expect(response.body).to include('Refusés', 'Évolution jour par jour')
      end

      it 'renders the campaigns with their last failure' do
        failing = row.dup.tap do |r|
          r.name = 'papotages_invitation_j7'
          r.failed = 2
          r.last_run_total = 2
          r.last_run_failed = 2
          r.last_failure_at = Time.zone.now
          r.last_failure_reason = 'error in template language: outing.address'
        end
        allow(MailjetDashboardService).to receive(:call).and_return(result.tap { |r| r.rows = [failing, row] })

        get :emails

        expect(response.body).to include('papotages_invitation_j7', 'error in template language: outing.address', 'label-danger', 'label-success')
      end

      it 'flags a silent campaign with its rhythm and its trigger, and lists apart the campaigns outside the registry' do
        silent = row.dup.tap do |r|
          r.name = 'first_steps_papotages_invitation'
          r.total = r.delivered = r.last_run_total = 0
          r.last_sent_at = nil
          r.silent = true
          r.silence_after = 14.days.to_i
        end
        unknown = row.dup.tap { |r| r.name = 'mystery_campaign'; r.unregistered = true }
        allow(MailjetDashboardService).to receive(:call).and_return(result.tap { |r| r.rows = [silent, row, unknown] })

        get :emails

        expect(response.body).to include('Silencieux', 'au moins tous les 14 j', 'Jamais', 'send_papotages_invitation_email', 'Campagnes hors registre', 'mystery_campaign')
        expect(response.body.index('Campagnes hors registre')).to be < response.body.index('mystery_campaign')
        expect(response.body.index('first_steps_papotages_invitation')).to be < response.body.index('Campagnes hors registre')
      end

      it 'has no section for the campaigns outside the registry when there are none' do
        get :emails

        expect(response.body).not_to include('Campagnes hors registre')
      end

      it 'recomputes on demand, then shows the page' do
        expect(MailjetDashboardService).to receive(:call).with(refresh: true).and_return(result)

        post :refresh_emails

        expect(response).to redirect_to(admin_super_admin_emails_path)
      end

      it 'tells when it can not recompute' do
        allow(MailjetDashboardService).to receive(:call).and_raise(MailjetDashboardService::Error, 'Mailjet 401')

        post :refresh_emails

        expect(response).to redirect_to(admin_super_admin_emails_path)
        expect(flash[:error]).to eq 'Recalcul impossible : Mailjet 401'
      end

      it 'shows the error when Mailjet can not be read' do
        allow(MailjetDashboardService).to receive(:call).and_raise(MailjetDashboardService::Error, 'Mailjet 401')

        get :emails

        expect(response).to have_http_status(:ok)
        expect(assigns(:error)).to eq 'Mailjet 401'
      end
    end

    context 'as a simple admin' do
      let!(:admin) { admin_basic_login }

      it 'is refused' do
        expect(MailjetDashboardService).not_to receive(:call)

        get :emails

        expect(response).to redirect_to(new_session_path(continue: '/super_admin/emails'))
      end

      it 'can not force a recompute either' do
        expect(MailjetDashboardService).not_to receive(:call)

        post :refresh_emails

        expect(response).to redirect_to(new_session_path)
      end
    end
  end
end
