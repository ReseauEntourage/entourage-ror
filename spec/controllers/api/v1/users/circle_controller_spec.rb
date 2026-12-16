require 'rails_helper'

describe Api::V1::Users::CircleController, type: :controller do
  let(:user) { create(:pro_user) }
  let(:friend) { create(:pro_user) }
  let(:conversation) { create(:conversation) }
  let(:result) { JSON.parse(response.body) }

  before do
    allow_any_instance_of(User).to receive(:default_neighborhood).and_return(nil)
    [user, friend].each { |u| create(:join_request, joinable: conversation, user: u, status: :accepted) }
  end

  describe 'GET show' do
    context 'not logged in' do
      before { get :show, params: { user_id: user.id } }
      it { expect(response.status).to eq(401) }
    end

    context 'logged in' do
      before { get :show, params: { user_id: user.id, token: user.token } }

      it { expect(response.status).to eq(200) }
      it { expect(result['circle']['close'].map { |u| u['id'] }).to eq([friend.id]) }
      it { expect(result['circle']['events']).to eq([]) }
      it { expect(result['circle']['groups']).to eq([]) }
      it { expect(result['circle']['counts']).to eq('close' => 1, 'events' => 0, 'groups' => 0) }
    end

    context 'accessible as me' do
      before { get :show, params: { user_id: 'me', token: user.token } }
      it { expect(response.status).to eq(200) }
    end

    context "another user's id" do
      let(:other_user) { create(:pro_user) }

      it 'raises not found' do
        expect {
          get :show, params: { user_id: other_user.id, token: user.token }
        }.to raise_error(ActiveRecord::RecordNotFound)
      end
    end
  end
end
