require 'rails_helper'
include AuthHelper

describe Admin::EntouragesController do

  let!(:user) { admin_basic_login }
  let!(:main_moderator) { create :admin_user }

  describe 'GET #index' do
    context 'has entourages' do
      let!(:entourage_list) { FactoryBot.create_list(:entourage, 2, :joined) }
      before { get :index, params: { moderator_id: :any } }

      it { expect(assigns(:entourages).map(&:id)).to match_array(entourage_list.map(&:id)) }
    end

    context 'has no entourages' do
      before { get :index, params: { moderator_id: :any } }
      it { expect(assigns(:entourages)).to eq([]) }
    end
  end

  describe 'POST create action' do
    let(:success) {
      post :create, params: { entourage: {
        group_type: 'action',
        title: 'Groupe de voisins',
        description: 'Description du groupe de voisins',
        latitude: 1,
        longitude: 2,
        entourage_type: 'ask_for_help',
        display_category: 'social',
      }}
    }

    it { expect { success }.to change { Entourage.where(group_type: :action).count }.by(1) }
  end

  describe 'POST create outing' do
    context 'live' do
      let(:success) {
        post :create, params: { entourage: {
          group_type: :outing,
          title: 'Groupe de voisins',
          description: 'Groupe de voisins',
          entourage_type: 'ask_for_help',
          display_category: 'social',
          latitude: 1,
          longitude: 2,
          metadata: {
            starts_at: {
              date: 1.day.from_now.to_date,
              hour: 7,
              min: 30,
            },
            ends_at: {
              date: 2.days.from_now.to_date,
              hour: 7,
              min: 30,
            },
            google_place_id: 'ChIJFzXXy-xt5kcRg5tztdINnp0',
            place_name: 'Le Dorothy',
            street_address: '85 bis rue de Ménilmontant, 75020 Paris, France',
            reserved_female: 'false',
          },
        }}
      }

      it { expect { success }.to change { Entourage.where(group_type: :outing).count }.by(1) }

      context 'changes reserved_female to false' do
        before { success }

        it { expect(Outing.find_by_title('Groupe de voisins').reserved_female).to be(false)}
      end
    end

    context 'online' do
      let(:success) {
        post :create, params: { entourage: {
          group_type: :outing,
          title: 'Groupe de voisins',
          description: 'Groupe de voisins',
          entourage_type: 'ask_for_help',
          display_category: 'social',
          online: true,
          metadata: {
            starts_at: {
              date: 1.day.from_now.to_date,
              hour: 7,
              min: 30,
            },
            ends_at: {
              date: 2.days.from_now.to_date,
              hour: 7,
              min: 30,
            },
          },
        }}
      }

      it { expect { success }.to change { Entourage.where(group_type: :outing).count }.by(1) }
    end
  end

  describe 'GET #show' do
    let(:entourage) { FactoryBot.create(:entourage) }
    before { get :show, params: { id: entourage.to_param } }
    it { expect(assigns(:entourage)).to eq(entourage) }
  end

  describe 'GET #show_members' do
    render_views

    let(:member) { create(:public_user, phone: '+33612345678') }
    let(:first_member) { create(:public_user) }

    # outing header links to Salesforce
    before { allow_any_instance_of(SalesforceServices::Outing).to receive(:url).and_return(nil) }
    before { create(:join_request, joinable: entourage, user: member, status: :accepted) }
    before { create(:join_request, joinable: entourage, user: first_member, status: :accepted).update_column(:accepted_at, 1.day.ago) }
    before { get :show_members, params: { id: entourage.to_param } }

    def row_position user
      response.body.index("(##{user.id})")
    end

    context 'on an action' do
      let(:entourage) { create(:entourage) }

      it { expect(assigns(:entourage)).to eq(entourage) }
      it { expect(response.body).not_to include('Téléphone') }
      it { expect(response.body).not_to include(member.phone) }
      it { expect(row_position(member)).to be < row_position(first_member) }
    end

    context 'on an outing' do
      let(:entourage) { create(:outing) }

      it { expect(response.body).to include('Téléphone') }
      it { expect(response.body).to include(member.phone) }
      it { expect(row_position(first_member)).to be < row_position(member) }
    end
  end

  describe 'GET #show_members sorting' do
    render_views

    let(:entourage) { create(:outing) }
    let(:woman) { create(:public_user, gender: 'female') }
    let(:man) { create(:public_user, gender: 'male') }
    let(:unknown) { create(:public_user) }

    before { allow_any_instance_of(SalesforceServices::Outing).to receive(:url).and_return(nil) }
    before do
      [man, unknown, woman].each_with_index do |u, i|
        create(:join_request, joinable: entourage, user: u, status: :accepted).update_column(:accepted_at, i.days.ago)
      end
    end

    def position(user) = response.body.index("(##{user.id})")

    it 'sorts by gender, members without gender last' do
      get :show_members, params: { id: entourage.to_param, sort: 'gender' }
      expect(position(woman)).to be < position(man)
      expect(position(man)).to be < position(unknown)
    end

    it 'has a bulk unsubscribe form with a checkbox per member except the creator' do
      get :show_members, params: { id: entourage.to_param }
      expect(response.body).to include("/entourages/#{entourage.id}/users/destroy_many")
      expect(response.body).to include(%(id="user_ids_#{man.id}"))
      expect(response.body).not_to include(%(id="user_ids_#{entourage.user_id}"))
    end

    it 'sorts by gender descending' do
      get :show_members, params: { id: entourage.to_param, sort: 'gender', dir: 'desc' }
      expect(position(man)).to be < position(woman)
    end
  end

  describe 'GET #show_members profile photos' do
    render_views

    let(:entourage) { create(:outing) }

    before { allow_any_instance_of(SalesforceServices::Outing).to receive(:url).and_return(nil) }

  # Counts the SQL queries of an action, schema and transaction bookkeeping excluded.
  def count_queries
    count = 0
    counter = ->(*, payload) { count += 1 unless %w[SCHEMA TRANSACTION].include?(payload[:name]) || payload[:sql] =~ /\A(BEGIN|COMMIT|SAVEPOINT|RELEASE)/ }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { yield }
    count
  end

    def join(user)
      create(:join_request, joinable: entourage, user: user, status: :accepted)
    end

    it 'shows the profile photo thumbnail next to the gender, only for members who have one' do
      with_photo = create(:public_user, gender: 'female', avatar_key: 'photo.jpg')
      without_photo = create(:public_user, gender: 'male')
      [with_photo, without_photo].each { |user| join(user) }

      get :show_members, params: { id: entourage.to_param }

      expect(response.body.scan('300x300/avatar.jpg').count).to eq 1
      expect(response.body).to match(%r{<img[^>]*alt="#{with_photo.full_name}"})
    end

    it 'does not run more queries with more members' do
      2.times { join(create(:public_user, gender: 'female', avatar_key: 'photo.jpg')) }
      get :show_members, params: { id: entourage.to_param } # warm up
      few = count_queries { get :show_members, params: { id: entourage.to_param } }

      6.times { join(create(:public_user, gender: 'male', avatar_key: 'photo.jpg')) }
      many = count_queries { get :show_members, params: { id: entourage.to_param } }

      expect(many).to eq few
    end
  end

  describe 'GET #show_messages' do
    let(:entourage) { FactoryBot.create(:entourage) }
    before { get :show_messages, params: { id: entourage.to_param } }
    it { expect(assigns(:entourage)).to eq(entourage) }
  end

  describe 'DELETE destroy_message' do
    context 'on chat_message' do
      let(:entourage) { create(:entourage) }
      let(:chat_message) { create(:chat_message, messageable: entourage, content: 'foo') }
      let(:result) { chat_message.reload }

      before { delete :destroy_message, params: { id: chat_message.id, type: 'ChatMessage' }}

      it { expect(result.deleted?).to eq(true) }
      it { expect(result.deleter_id).to eq(user.id) }
      it { expect(result.content).to eq('') }
      it { expect(result.content(true)).to eq('foo') }
    end

    context 'on join_request' do
      let(:entourage) { create(:entourage) }
      let(:join_request) { create(:join_request, joinable: entourage, message: 'foo') }
      let(:result) { join_request.reload }

      before { delete :destroy_message, params: { id: join_request.id, type: 'JoinRequest' }}

      it { expect(result.message).to be_nil }
    end
  end

  describe 'GET #edit_image' do
    context 'no access when action' do
      let(:entourage) { FactoryBot.create(:entourage) }
      before { get :edit_image, params: { id: entourage.to_param } }
      it { should redirect_to edit_admin_entourage_path(entourage) }
      it { expect(response.code).to eq('302') }
    end

    context 'access when outing' do
      let(:outing) { FactoryBot.create(:outing) }
      before { get :edit_image, params: { id: outing.to_param } }
      it { should_not redirect_to edit_admin_entourage_path(outing) }
      it { expect(response.code).to eq('200') }
    end
  end

  describe 'PUT #update_image' do
    let(:entourage_image) { FactoryBot.create(:entourage_image) }

    context 'no access when action' do
      let(:entourage) { FactoryBot.create(:entourage) }
      it {
        expect_any_instance_of(Entourage).not_to receive(:save)
        put :update_image, params: { id: entourage.to_param, entourage: { entourage_image_id: entourage_image.id } }
      }
    end

    context 'access when outing' do
      let(:outing) { FactoryBot.create(:outing) }
      it {
        expect_any_instance_of(Entourage).to receive(:save)
        put :update_image, params: { id: outing.to_param, entourage: { entourage_image_id: entourage_image.id } }
      }
    end
  end

  describe 'POST close' do
    context 'blacklisted actions are closable' do
      let(:entourage) { FactoryBot.create(:entourage, status: :blacklisted) }
      before { post :close, params: { id: entourage.to_param } }

      it { should redirect_to admin_entourage_path(entourage) }
      it { expect(response.code).to eq('302') }
      it { expect(entourage.reload.status).to eq('closed') }
    end

    context 'open actions are closable' do
      let(:entourage) { FactoryBot.create(:entourage, status: :open) }
      before { post :close, params: { id: entourage.to_param } }

      it { should redirect_to admin_entourage_path(entourage) }
      it { expect(response.code).to eq('302') }
      it { expect(entourage.reload.status).to eq('closed') }
    end

    context 'full outings are closable' do
      let(:outing) { FactoryBot.create(:outing, :outing_class, status: :full) }
      before { post :close, params: { id: outing.to_param } }

      it { should redirect_to admin_entourage_path(outing) }
      it { expect(response.code).to eq('302') }
      it { expect(outing.reload.status).to eq('closed') }
    end
  end

  describe 'GET cancellation' do
    context 'actions are not cancellable' do
      let(:entourage) { FactoryBot.create(:entourage) }
      before { get :cancellation, params: { id: entourage.to_param } }

      it { should redirect_to edit_admin_entourage_path(entourage) }
      it { expect(response.code).to eq('302') }
    end

    context 'outings are cancellable' do
      let(:outing) { FactoryBot.create(:outing) }
      before { get :cancellation, params: { id: outing.to_param } }

      it { should_not redirect_to edit_admin_entourage_path(outing) }
      it { expect(response.code).to eq('200') }
    end
  end

  describe 'POST cancel' do
    context 'actions are not cancellable' do
      let(:entourage) { FactoryBot.create(:entourage) }
      before { post :cancel, params: { id: entourage.to_param, entourage: { cancellation_message: 'message' } } }

      it { should redirect_to cancellation_admin_entourage_path(entourage) }
      it { expect(response.code).to eq('302') }
    end

    context 'outings are cancellable' do
      let(:outing) { FactoryBot.create(:outing, :outing_class) }
      before { post :cancel, params: { id: outing.to_param, entourage: { cancellation_message: 'message' } } }

      it { should redirect_to admin_entourage_path(outing) }
      it { expect(response.code).to eq('302') }
    end

    context 'cancellable outings should be cancelled' do
      let(:outing) { FactoryBot.create(:outing, :outing_class) }
      before {
        expect(EntourageServices::EntourageBuilder).to receive(:cancel).with(
        entourage: outing,
        params: { cancellation_message: 'message' }
      )}

      it { post :cancel, params: { id: outing.to_param, entourage: { cancellation_message: 'message' } } }
    end
  end
end
