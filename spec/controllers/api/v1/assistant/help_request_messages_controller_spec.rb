require 'rails_helper'

# A message to the author of a request of help, in the name of the user, designated by the id of the request.
describe Api::V1::Assistant::HelpRequestMessagesController, type: :controller do
  let(:user) { create :public_user, token: 'user-secret-token', first_name: 'Camille' }
  let(:author) { create :public_user, first_name: 'Sam', last_name: 'Durand' }
  let!(:help_request) { create :solicitation, user: author, title: 'Besoin de courses', latitude: 48.851, longitude: 2.351 }
  let(:text) { "Bonjour, je peux vous aider pour les courses, c'est quand ?" }

  def call_action(key:, api_key:, token:, params:)
    request.headers['X-API-KEY'] = api_key if api_key
    request.headers['Authorization'] = "Bearer #{token}" if token
    request.headers['Idempotency-Key'] = key if key
    post :deliver, params: params, as: :json
  end

  let(:valid_params) { { id: help_request.uuid_v2, message: text } }
  let(:other_params) { valid_params.merge(message: 'Autre texte') }
  let(:action_type) { 'help_request.contact' }
  let(:subject_class) { ChatMessage }

  it_behaves_like 'an assistant action'

  it 'is routed to POST /api/v1/assistant/help_requests/:id/messages' do
    expect(post: '/api/v1/assistant/help_requests/abc/messages').to route_to('api/v1/assistant/help_request_messages#deliver', id: 'abc')
  end

  context 'when it runs' do
    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('ASSISTANT_API_KEY').and_return('assistant-secret-key')
      allow(ENV).to receive(:[]).with('ASSISTANT_ACTIONS_ENABLED').and_return('true')
    end

    def deliver(params = valid_params, key: SecureRandom.uuid, token: user.token)
      @controller = described_class.new
      call_action(key: key, api_key: 'assistant-secret-key', token: token, params: params)
    end

    def body
      JSON.parse(response.body)
    end

    it 'sends the text to the author of the request, in a private conversation with the user, untouched' do
      deliver

      message = ChatMessage.find(body['messageId'])
      expect(response.status).to eq(201)
      expect(message).to have_attributes(user_id: user.id, content: text, message_type: 'text')
      expect(message.messageable.members.pluck(:id)).to match_array([user.id, author.id])
    end

    it 'answers the message id and whether it opened the conversation: nothing that leads back to the author' do
      deliver

      expect(body.keys).to match_array(%w[messageId firstMessage])
      expect(response.body).not_to include(author.uuid)
    end

    it 'counts as a first message of the follow-up once, when it opens the conversation' do
      key = SecureRandom.uuid

      deliver(key: key)
      expect(AssistantAction.last.action_type).to eq('help_request.contact')
      expect(body['firstMessage']).to eq(true)
      expect(AssistantAction.first_messages_count(user)).to eq(1)

      deliver(key: key)
      expect(AssistantAction.first_messages_count(user)).to eq(1)

      deliver(valid_params.merge(message: 'Un deuxième message'))
      expect(body['firstMessage']).to eq(false)
      expect(AssistantAction.first_messages_count(user)).to eq(1)
    end

    it 'sends the message once when the request is replayed' do
      key = SecureRandom.uuid

      expect { 2.times { deliver(key: key) } }.to change { ChatMessage.count }.by(1)
    end

    it 'refuses to write to the author of the own request of the user' do
      own = create :solicitation, user: user, latitude: 48.851, longitude: 2.351

      deliver(valid_params.merge(id: own.uuid_v2))

      expect([response.status, body.dig('error', 'code')]).to eq([400, 'CANNOT_CONTACT_OWN_REQUEST'])
      expect(ChatMessage.count).to eq(0)
    end

    it 'refuses a request that is no longer visible, unknown, or the id of an offer' do
      offer = create :contribution, user: author, latitude: 48.851, longitude: 2.351
      help_request.update_columns(status: 'closed')

      [help_request.uuid_v2, offer.uuid_v2, 'unknown'].each do |id|
        deliver(valid_params.merge(id: id))

        expect([response.status, body.dig('error', 'code')]).to eq([404, 'NOT_FOUND'])
      end
      expect(ChatMessage.count).to eq(0)
    end

    it 'refuses an author that cannot be written to, always with the same answer and no reason' do
      blocked_the_user = create :public_user
      UserBlockedUser.create!(user_id: blocked_the_user.id, blocked_user_id: user.id)
      blocked_by_the_user = create :public_user
      UserBlockedUser.create!(user_id: user.id, blocked_user_id: blocked_by_the_user.id)
      deleted = create(:public_user).tap { |u| u.update_columns(deleted: true) }
      anonymized = create(:public_user).tap { |u| u.update_columns(validation_status: 'anonymized') }

      answers = [blocked_the_user, blocked_by_the_user, deleted, anonymized].map do |writer|
        request_of_writer = create :solicitation, user: writer, latitude: 48.851, longitude: 2.351
        deliver(valid_params.merge(id: request_of_writer.uuid_v2))
        [response.status, response.body]
      end

      expect(answers.uniq).to eq([[404, { error: { code: 'RECIPIENT_UNAVAILABLE', message: 'This member cannot be written to.' } }.to_json]])
      expect(ChatMessage.count).to eq(0)
    end

    it 'refuses a message without text' do
      deliver(valid_params.merge(message: ''))

      expect([response.status, body.dig('error', 'code')]).to eq([400, 'INVALID_PARAMS'])
    end

    it 'refuses a message that is not a text (an object or a list) and sends nothing' do
      [{ text: 'Bonjour' }, ['Bonjour']].each do |not_a_text|
        expect { deliver(valid_params.merge(message: not_a_text)) }.not_to change { ChatMessage.count }

        expect([response.status, body.dig('error', 'code')]).to eq([400, 'INVALID_PARAMS'])
      end
    end

    it 'refuses a user who left the private conversation with the author, whatever the route' do
      conversation = ConversationService.build_conversation(participant_ids: [user.id, author.id], creator_id: user.id)
      conversation.create_from_join_requests!
      JoinRequest.where(joinable: conversation, user_id: user.id).update_all(status: 'cancelled')

      expect { deliver }.not_to change { ChatMessage.count }

      expect([response.status, body.dig('error', 'code')]).to eq([403, 'NOT_A_MEMBER'])
    end
  end
end
