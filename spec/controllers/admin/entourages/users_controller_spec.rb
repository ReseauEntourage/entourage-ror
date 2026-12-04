require 'rails_helper'
include AuthHelper

describe Admin::Entourages::UsersController do
  let!(:admin) { admin_basic_login }
  let(:entourage) { FactoryBot.create(:outing) }
  let(:members) { create_list(:public_user, 3) }

  before do
    members.each { |m| create(:join_request, joinable: entourage, user: m, status: :accepted) }
  end

  def status_of(user)
    JoinRequest.find_by(joinable: entourage, user: user).status
  end

  describe 'DELETE #destroy_many' do
    it 'unsubscribes only the selected members' do
      delete :destroy_many, params: { entourage_id: entourage.id, user_ids: [members[0].id.to_s, members[1].id.to_s] }

      expect(status_of(members[0])).to eq('cancelled')
      expect(status_of(members[1])).to eq('cancelled')
      expect(status_of(members[2])).to eq('accepted')
      expect(response).to redirect_to(show_members_admin_entourage_path(entourage))
      expect(flash[:notice]).to eq('2 membre(s) désinscrit(s)')
    end

    it 'never unsubscribes the creator' do
      create(:join_request, joinable: entourage, user: entourage.user, status: :accepted)
      delete :destroy_many, params: { entourage_id: entourage.id, user_ids: [entourage.user_id.to_s, members[0].id.to_s] }

      expect(status_of(entourage.user)).to eq('accepted')
      expect(status_of(members[0])).to eq('cancelled')
    end

    it 'leaves alone users who are not members' do
      stranger = create(:public_user)
      other = FactoryBot.create(:outing)
      create(:join_request, joinable: other, user: stranger, status: :accepted)

      delete :destroy_many, params: { entourage_id: entourage.id, user_ids: [stranger.id.to_s] }

      expect(JoinRequest.find_by(joinable: other, user: stranger).status).to eq('accepted')
    end

    it 'asks for a selection when there is none' do
      delete :destroy_many, params: { entourage_id: entourage.id }

      expect(flash[:error]).to eq('Aucun membre sélectionné')
      expect(members.map { |m| status_of(m) }.uniq).to eq(['accepted'])
    end
  end
end
