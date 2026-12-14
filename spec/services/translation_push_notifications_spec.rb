require 'rails_helper'

# The notification of a new chat message (post, comment, private message) is triggered when its Translation
# row is created (PushNotificationTriggerObserver: "chat_messages on creation are triggered when translations are
# triggered"). Whatever happens to the translation (service down, quota, no key, translations disabled, nothing to
# translate), the notification must be sent, once.
describe 'Notifications of new chat messages, whatever the translation' do
  let(:url) { TranslationServices::GoogleClient::ENDPOINT.to_s }
  let(:french) { create(:public_user, lang: 'fr') }
  let(:other_french) { create(:public_user, lang: 'fr') }
  let(:english) { create(:public_user, lang: 'en') }
  let(:neighborhood) { create(:neighborhood) }
  let(:same_language) { create(:conversation, participants: [french, other_french]) }
  let(:mixed_languages) { create(:conversation, participants: [french, english]) }

  let(:ok) { { body: { data: { translations: [{ translatedText: 'Hello' }] } }.to_json } }
  let(:down) { { status: 503, body: { error: { status: 'UNAVAILABLE', message: 'down' } }.to_json } }
  let(:quota) { { status: 429, body: { error: { status: 'RESOURCE_EXHAUSTED', message: 'quota' } }.to_json } }
  let(:refused) { { status: 403, body: { error: { status: 'PERMISSION_DENIED', message: 'key' } }.to_json } }

  around do |example|
    Sidekiq::Testing.fake! do
      Sidekiq::Worker.clear_all
      example.run
    end
  end

  before do
    # the real translation, which the suite stubs
    [ChatMessage, Entourage, Neighborhood].each { |klass| klass.any_instance.stub(:translate_field!).and_call_original }
    # the users and conversations above create their own records: only what follows is observed
    french && other_french && english && neighborhood && same_language && mixed_languages
    Sidekiq::Worker.clear_all
  end

  after do
    [ChatMessage, Entourage, Neighborhood].each { |klass| klass.any_instance.stub(:translate_field!).and_return('foo') }
  end

  def pushes_for message
    PushNotificationTriggerJob.jobs.select { |job| job['args'].first(3) == ['ChatMessage', 'create', message.id] }
  end

  # creates the message and runs what is enqueued, the way Sidekiq does: a failing job is run again, up to `runs` times
  def post_message messageable, author, runs: 1
    message = create(:chat_message, messageable: messageable, user: author, content: 'Bonjour à tous')

    runs.times do
      TranslatorJob.drain
    rescue StandardError
      nil # a failed job is retried by Sidekiq
    end

    message
  end

  { 'a post in a neighborhood' => -> { [neighborhood, french] },
    'a private message between users of the same language' => -> { [same_language, french] },
    'a private message between users of different languages' => -> { [mixed_languages, french] } }.each do |name, target|
    context "for #{name}" do
      let(:messageable) { instance_exec(&target).first }
      let(:author) { instance_exec(&target).last }

      [
        ['the translation works', { key: 'test-key', answer: :ok }],
        ['the service is down', { key: 'test-key', answer: :down }],
        ['the quota is exhausted', { key: 'test-key', answer: :quota }],
        ['the key is refused', { key: 'test-key', answer: :refused }],
        ['there is no key', { key: nil, answer: :ok }],
        ['the translations are disabled', { key: 'test-key', answer: :ok, disabled: true }]
      ].each do |situation, options|
        it "notifies once when #{situation}" do
          stub_request(:post, url).to_return(send(options[:answer]))

          message = nil
          with_env('GOOGLE_TRANSLATE_API_KEY' => options[:key], 'DISABLE_TRANSLATIONS_ON_WRITE' => (options[:disabled] ? 'true' : nil)) do
            message = post_message(messageable, author, runs: 3)
          end

          expect(pushes_for(message).size).to eq 1
        end
      end
    end
  end

  it 'does not retry, and reports, a key that is refused' do
    stub_request(:post, url).to_return(refused)
    message = create(:chat_message, messageable: mixed_languages, user: french, content: 'Bonjour')
    expect(Sentry).to receive(:capture_exception).with(instance_of(TranslationServices::GoogleClient::RequestFailed))

    with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { expect { TranslatorJob.drain }.not_to raise_error }
    expect(pushes_for(message).size).to eq 1
  end

  it 'still translates, and notifies once, for a message between users of different languages' do
    stub_request(:post, url).to_return(ok)

    message = with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { post_message(mixed_languages, french) }

    expect(Translation.find_by(instance: message).en.content).to eq 'Hello'
    expect(pushes_for(message).size).to eq 1
  end

  it 'finishes the translation on the retry of a failed one, without a second notification' do
    stub_request(:post, url).to_return(down, ok)
    message = nil

    with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') do
      message = create(:chat_message, messageable: mixed_languages, user: french, content: 'Bonjour à tous')
      expect { TranslatorJob.drain }.to raise_error(TranslationServices::GoogleClient::RequestFailed)
      # the retry of Sidekiq
      TranslatorJob.perform_async('ChatMessage', message.id)
      TranslatorJob.drain
    end

    expect(Translation.find_by(instance: message).en.content).to eq 'Hello'
    expect(pushes_for(message).size).to eq 1
  end
end
