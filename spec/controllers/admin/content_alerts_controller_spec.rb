require 'rails_helper'
include AuthHelper

describe Admin::ContentAlertsController do
  let!(:admin) { admin_basic_login }
  let(:user) { create(:public_user) }
  let(:action) { create(:solicitation, user: user, title: 'Imprimer mon curriculum') }
  let(:offer) { create(:contribution, title: 'Atelier curriculum') }

  def alert **attributes
    ContentAlert.create!({ user: user, action_id: action.id, target_id: offer.id, kind: 'new_content', similarity: 0.71 }.merge(attributes))
  end

  describe 'GET #index' do
    render_views

    it 'lists the alerts that wait for a moderator, with the counters' do
      alert
      alert(target_id: create(:contribution).id, status: 'sent', sent_at: 1.hour.ago)

      get :index

      expect(response).to be_successful
      expect(assigns(:content_alerts).map(&:target_id)).to eq([offer.id])
      expect(assigns(:counts)).to include('proposed' => 1, 'sent' => 1)
      expect(response.body).to include('Atelier curriculum', 'Valider', 'Rejeter', '71 %')
    end

    it 'shows another status' do
      alert(status: 'rejected')

      get :index, params: { status: 'rejected' }

      expect(assigns(:content_alerts).count).to eq(1)
    end

    it 'falls back on the waiting alerts for an unknown status' do
      get :index, params: { status: 'banana' }

      expect(assigns(:status)).to eq('proposed')
    end
  end

  describe 'PATCH #approve' do
    it 'validates the alert for the next run, and records who' do
      one = alert

      patch :approve, params: { id: one.id }

      expect(one.reload).to have_attributes(status: 'approved', reviewed_by_id: admin.id)
      expect(response).to redirect_to(admin_content_alerts_path)
    end

    it 'does not decide twice' do
      one = alert(status: 'rejected')

      patch :approve, params: { id: one.id }

      expect(one.reload.status).to eq('rejected')
      expect(flash[:notice]).to include("n'attendait plus")
    end
  end

  describe 'PATCH #reject' do
    it 'rejects the alert' do
      one = alert

      patch :reject, params: { id: one.id }

      expect(one.reload).to have_attributes(status: 'rejected', reviewed_by_id: admin.id)
    end
  end
end
