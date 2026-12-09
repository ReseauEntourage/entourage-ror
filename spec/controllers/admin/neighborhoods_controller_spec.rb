require 'rails_helper'
include AuthHelper

describe Admin::NeighborhoodsController do
  let!(:user) { admin_basic_login }

  describe 'GET #index' do
    let(:result) { assigns(:neighborhoods).map(&:id) }

    context 'has neighborhoods' do
      let!(:neighborhood_list) { create_list(:neighborhood, 2) }

      before { get :index }

      it { expect(result).to match_array(neighborhood_list.map(&:id)) }
    end

    context 'has no neighborhoods' do
      before { get :index }

      it { expect(result).to eq([]) }
    end

    context 'a scheduled post with an image is not flagged as unread moderation content' do
      let!(:neighborhood) { create(:neighborhood) }
      let!(:scheduled_post) { create(:chat_message, messageable: neighborhood, status: :scheduled, image_url: 'foo') }

      before { get :index }

      it { expect(assigns(:neighborhoods).first.unread_images).to eq(false) }
    end

    context 'a published post with an image is flagged as unread moderation content' do
      let!(:neighborhood) { create(:neighborhood) }
      let!(:published_post) { create(:chat_message, messageable: neighborhood, status: :active, image_url: 'foo') }

      before { get :index }

      it { expect(assigns(:neighborhoods).first.unread_images).to eq(true) }
    end
  end

  describe 'GET #edit' do
    let!(:neighborhood) { create(:neighborhood) }

    before { get :edit, params: { id: neighborhood.to_param } }

    it { expect(assigns(:neighborhood).id).to eq(neighborhood.id) }
  end

  describe 'PUT #update' do
    let!(:neighborhood) { create(:neighborhood, name: 'foo') }

    context 'common field' do
      before { put :update, params: { id: neighborhood.id, neighborhood: { name: 'bar' } } }

      it { expect(neighborhood.reload.name).to eq('bar')}
    end
  end

  describe 'POST message' do
    let(:params) { { content: 'foo' } }
    let(:request) { post :message, params: { id: neighborhood.id, chat_message: params } }

    context 'member' do
      let!(:neighborhood) { create(:neighborhood, participants: [user]) }

      it { expect { request }.not_to change { JoinRequest.count } }
      it { expect { request }.to change { ChatMessage.count }.by(1) }
    end

    context 'not a member' do
      let!(:neighborhood) { create(:neighborhood) }

      it { expect { request }.to change { JoinRequest.count }.by(1) }
      it { expect { request }.to change { ChatMessage.count }.by(1) }
    end

    context 'cancelled member' do
      let!(:neighborhood) { create(:neighborhood, cancelled_participants: [user]) }

      it { expect { request }.not_to change { JoinRequest.count } }
      it { expect { request }.to change { ChatMessage.count }.by(1) }

      context 'update join_request status' do
        let(:join_request) { JoinRequest.find_by(joinable: neighborhood, user: user) }

        before { request }

        it { expect(join_request.reload.status).to eq(JoinRequest::ACCEPTED_STATUS) }
      end
    end

    context 'message comment' do
      let(:params) { { content: 'foo', parent_id: chat_message.id } }

      let!(:neighborhood) { create(:neighborhood, participants: [user]) }
      let!(:chat_message) { create(:chat_message, messageable: neighborhood)}

      it { expect { request }.not_to change { JoinRequest.count } }
      it { expect { request }.to change { ChatMessage.count }.by(1) }

      context 'child of her parent' do
        before { request }

        it { expect(chat_message.reload.child_ids).to eq([ChatMessage.last.id]) }
      end
    end

    context 'scheduled' do
      let!(:neighborhood) { create(:neighborhood, participants: [user]) }

      around { |example| Sidekiq::Testing.disable!(&example) }

      context 'with a valid future date' do
        let(:params) {
          {
            content: 'foo',
            scheduled: '1',
            scheduled_date: 1.day.from_now.to_date.strftime('%d/%m/%Y'),
            scheduled_hour: '10',
            scheduled_minute: '00'
          }
        }

        it { expect { request }.to change { ChatMessage.count }.by(1) }
        it { expect { request }.to change { ScheduledPublication.count }.by(1) }

        it 'creates the chat_message with a scheduled status, hidden from the feed' do
          request

          message = ChatMessage.last
          expect(message.status).to eq('scheduled')
        end

        it 'schedules the publish job at the requested time' do
          request

          scheduled_publication = ScheduledPublication.last
          job = Sidekiq::ScheduledSet.new.find { |j| j.args.first == scheduled_publication.id }
          expect(job).to be_present
        end
      end

      context 'with a date in the past' do
        let(:params) {
          {
            content: 'foo',
            scheduled: '1',
            scheduled_date: 1.day.ago.to_date.strftime('%d/%m/%Y'),
            scheduled_hour: '10',
            scheduled_minute: '00'
          }
        }

        it { expect { request }.not_to change { ChatMessage.count } }
        it { expect { request }.not_to change { ScheduledPublication.count } }
      end

      context 'without a date' do
        let(:params) { { content: 'foo', scheduled: '1' } }

        it { expect { request }.not_to change { ChatMessage.count } }
      end
    end
  end

  describe 'GET #show_posts' do
    render_views

    let!(:neighborhood) { create(:neighborhood) }
    let!(:published_post) { create(:chat_message, messageable: neighborhood, status: :active) }
    let!(:scheduled_post) { create(:chat_message, messageable: neighborhood, status: :scheduled) }
    let!(:scheduled_publication) { create(:scheduled_publication, publishable: scheduled_post, neighborhood: neighborhood, author: user) }

    before { get :show_posts, params: { id: neighborhood.id } }

    it { expect(assigns(:posts).map(&:id)).to eq([published_post.id]) }
    it { expect(assigns(:scheduled_publications).map(&:id)).to eq([scheduled_publication.id]) }
  end

  describe 'GET #show_posts with a failed scheduled post' do
    render_views

    let!(:neighborhood) { create(:neighborhood) }
    let!(:scheduled_post) { create(:chat_message, messageable: neighborhood, status: :scheduled) }
    let!(:failed_publication) { create(:scheduled_publication, publishable: scheduled_post, neighborhood: neighborhood, author: user, status: :failed) }

    before { get :show_posts, params: { id: neighborhood.id } }

    # @caution a failed publication must stay visible here with a way to retry it
    # (EN-9403: "Tu peux réessayer depuis le back-office")
    it { expect(assigns(:scheduled_publications).map(&:id)).to eq([failed_publication.id]) }
    it { expect(response.body).to include('Réessayer maintenant') }
  end

  describe 'GET #show_posts slack_id warning' do
    render_views

    let!(:neighborhood) { create(:neighborhood) }

    before { get :show_posts, params: { id: neighborhood.id } }

    context 'when the current user has no slack_id' do
      it { expect(response.body).to include("Ton identifiant Slack n'est pas renseigné") }
    end

    context 'when the current user has a slack_id' do
      let!(:user) { admin_basic_login.tap { |u| u.update!(slack_id: 'U123') } }

      it { expect(response.body).not_to include("Ton identifiant Slack n'est pas renseigné") }
    end
  end

  describe 'DELETE destroy_message' do
    let(:neighborhood) { FactoryBot.create(:neighborhood) }
    let(:chat_message) { FactoryBot.create(:chat_message, messageable: neighborhood, content: 'foo') }
    let(:result) { chat_message.reload }

    before { delete :destroy_message, params: { id: neighborhood.id, chat_message_id: chat_message.id }}

    it { expect(result.deleted?).to eq(true) }
    it { expect(result.deleter_id).to eq(user.id) }
    it { expect(result.content).to eq('') }
    it { expect(result.content(true)).to eq('foo') }
  end

  describe 'GET #show_members sorting' do
    let(:neighborhood) { FactoryBot.create(:neighborhood) }
    let(:woman) { create(:public_user, gender: 'female', goal: 'offer_help') }
    let(:man) { create(:public_user, gender: 'male', goal: 'ask_for_help') }
    let(:unknown) { create(:public_user, goal: nil) }
    let(:ids) { assigns(:requests).map { |r| r.user_id } }

    before do
      [man, unknown, woman].each_with_index do |u, i|
        create(:join_request, joinable: neighborhood, user: u, status: :accepted).update_column(:accepted_at, i.days.ago)
      end
    end

    it 'lists the most recent members first by default' do
      get :show_members, params: { id: neighborhood.id }
      expect(ids - [neighborhood.user_id]).to eq([man.id, unknown.id, woman.id])
    end

    it 'sorts by gender, members without gender last' do
      get :show_members, params: { id: neighborhood.id, sort: 'gender' }
      expect(ids.index(woman.id)).to be < ids.index(man.id)
      expect(ids.index(man.id)).to be < ids.index(unknown.id)
    end

    it 'sorts by gender descending' do
      get :show_members, params: { id: neighborhood.id, sort: 'gender', dir: 'desc' }
      expect(ids.index(man.id)).to be < ids.index(woman.id)
    end

    it 'sorts by profile' do
      get :show_members, params: { id: neighborhood.id, sort: 'profile' }
      expect(ids.index(man.id)).to be < ids.index(woman.id) # ask_for_help < offer_help
    end

    it 'ignores an unknown sort' do
      get :show_members, params: { id: neighborhood.id, sort: 'users.id; drop table users' }
      expect(response).to be_successful
    end
  end

  describe 'GET #show_members bulk unsubscribe' do
    render_views

    let(:neighborhood) { FactoryBot.create(:neighborhood) }
    let(:man) { create(:public_user) }

    before { create(:join_request, joinable: neighborhood, user: man, status: :accepted) }

    it 'has a bulk unsubscribe form with a checkbox per member except the admin' do
      get :show_members, params: { id: neighborhood.id }
      expect(response.body).to include("/neighborhoods/#{neighborhood.id}/users/destroy_many")
      expect(response.body).to include(%(id="user_ids_#{man.id}"))
      expect(response.body).not_to include(%(id="user_ids_#{neighborhood.user_id}"))
    end
  end

  describe 'GET #show_members profile photos' do
    render_views

    let(:neighborhood) { FactoryBot.create(:neighborhood) }

  # Counts the SQL queries of an action, schema and transaction bookkeeping excluded.
  def count_queries
    count = 0
    counter = ->(*, payload) { count += 1 unless %w[SCHEMA TRANSACTION].include?(payload[:name]) || payload[:sql] =~ /\A(BEGIN|COMMIT|SAVEPOINT|RELEASE)/ }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { yield }
    count
  end

    def join(user)
      create(:join_request, joinable: neighborhood, user: user, status: :accepted)
    end

    it 'shows the profile photo thumbnail next to the gender, only for members who have one' do
      with_photo = create(:public_user, gender: 'female', avatar_key: 'photo.jpg')
      without_photo = create(:public_user, gender: 'male')
      [with_photo, without_photo].each { |user| join(user) }

      get :show_members, params: { id: neighborhood.id }

      expect(response.body.scan('300x300/avatar.jpg').count).to eq 1
      expect(response.body).to match(%r{<img[^>]*alt="#{with_photo.full_name}"})
    end

    it 'does not run more queries with more members' do
      2.times { join(create(:public_user, gender: 'female', avatar_key: 'photo.jpg')) }
      get :show_members, params: { id: neighborhood.id } # warm up
      few = count_queries { get :show_members, params: { id: neighborhood.id } }

      6.times { join(create(:public_user, gender: 'male', avatar_key: 'photo.jpg')) }
      many = count_queries { get :show_members, params: { id: neighborhood.id } }

      expect(many).to eq few
    end
  end

  describe 'PUT #join' do
    let(:neighborhood) { FactoryBot.create(:neighborhood) }

    context 'user is admin' do
      before { put :join, params: { id: neighborhood.id } }

      it { expect(neighborhood.reload.member_ids).to match_array([neighborhood.user_id, user.id])}
    end

    context 'user is not admin' do
      let!(:user) { user_basic_login }

      before { put :join, params: { id: neighborhood.id } }

      it { expect(neighborhood.reload.member_ids).to match_array([neighborhood.user_id])}
    end
  end

  describe 'PUT #unjoin' do
    let(:neighborhood) { FactoryBot.create(:neighborhood, participants: [user]) }

    context 'user is admin' do
      before { put :unjoin, params: { id: neighborhood.id } }

      it { expect(neighborhood.reload.member_ids).to match_array([neighborhood.user_id])}
    end

    context 'user is not admin' do
      let!(:user) { user_basic_login }

      before { put :unjoin, params: { id: neighborhood.id } }

      it { expect(neighborhood.reload.member_ids).to match_array([neighborhood.user_id, user.id])}
    end
  end
end
