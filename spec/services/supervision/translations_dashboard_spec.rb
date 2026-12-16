require 'rails_helper'

describe Supervision::TranslationsDashboard do
  let(:now) { Time.zone.parse('2026-12-04 12:00') }

  # a translation of a chat message written in French
  def translation(translated: true, only: nil, at: now - 1.hour, from: 'fr', content: 'Bonjour')
    message = create(:chat_message, content: content, created_at: at)
    languages = Translation::LANGUAGES.map(&:to_s)
    attributes = languages.to_h do |lang|
      text = lang == from || (translated && (only.nil? || only.include?(lang))) ? "#{content} (#{lang})" : ''
      [lang, { 'content' => text }]
    end

    Translation.where(instance: message).delete_all # the observer may have created an empty one
    Translation.create!(instance: message, from_lang: from, created_at: at, updated_at: at, **attributes.symbolize_keys)
  end

  subject(:result) { described_class.call(now: now) }

  before { allow(Sidekiq::Queue).to receive(:new).with('translation').and_return(double(size: 0, latency: 0)) }

  it 'is ok when the translations are complete' do
    3.times { translation }

    expect(result.state).to eq :ok
    expect(result.languages.find { |l| l.lang == 'en' }).to have_attributes(expected: 3, translated: 3, rate: 100)
    expect(result.last_complete_at).to be_within(1.second).of(now - 1.hour)
  end

  it 'is in error when the recent translations are empty: the service answers nothing' do
    2.times { translation(translated: false) }
    translation

    expect(result.state).to eq :error
    expect(result.days.first).to have_attributes(total: 3, failed: 2)
    expect(result.languages.find { |l| l.lang == 'en' }).to have_attributes(expected: 3, translated: 1)
  end

  it 'warns when some languages are missing' do
    4.times { translation }
    translation(only: %w(en de))

    expect(result.state).to eq :warning
    expect(result.days.first.partial).to eq 1
  end

  it 'takes the source language into account' do
    translation(from: 'en', content: 'Hello')

    expect(result.languages.find { |l| l.lang == 'en' }.expected).to eq 0
    expect(result.languages.find { |l| l.lang == 'fr' }.expected).to eq 1
    expect(result.state).to eq :ok
  end

  it 'does not count an html translation reduced to its tags as translated' do
    message = create(:chat_message, content: '<p>Bonjour</p>')
    Translation.where(instance: message).delete_all
    Translation.create!(instance: message, from_lang: 'fr', fr: { 'content' => '<p>Bonjour</p>' }, en: { 'content' => '<p></p>' })

    expect(result.languages.find { |l| l.lang == 'en' }).to have_attributes(expected: 1, translated: 0)
  end

  it 'warns when there is nothing to judge' do
    expect(result.state).to eq :warning
    expect(result.sample_size).to eq 0
  end

  describe 'messages without any translation' do
    it 'counts the recent messages that have none' do
      3.times { translation }
      lost = create(:chat_message, content: 'Perdu', created_at: now - 2.hours)
      Translation.where(instance: lost).delete_all
      create(:chat_message, content: 'Trop récent', created_at: now - 1.minute)
      create(:chat_message, content: 'Trop ancien', created_at: now - 3.days)

      expect(result.messages.missing).to eq 1
      expect(result.messages.total).to eq 4
      expect(result.state).to eq :warning
    end

    it 'is in error when most of the recent messages are not translated' do
      6.times do
        message = create(:chat_message, content: 'Perdu', created_at: now - 2.hours)
        Translation.where(instance: message).delete_all
      end
      translation

      expect(result.state).to eq :error
    end
  end

  it 'warns when the queue is late' do
    allow(Sidekiq::Queue).to receive(:new).with('translation').and_return(double(size: 40, latency: 2.hours.to_f))
    3.times { translation }

    expect(result.state).to eq :warning
    expect(result.queue.size).to eq 40
  end

  it 'still answers when Redis is down' do
    allow(Sidekiq::Queue).to receive(:new).and_raise(Redis::CannotConnectError)
    3.times { translation }

    expect(result.queue).to be_nil
    expect(result.state).to eq :ok
  end

  describe 'private conversations' do
    it 'are judged neither as missing nor as partial translations' do
      french = create(:public_user, lang: 'fr')
      conversation = create(:conversation, participants: [french, create(:public_user, lang: 'fr')])
      message = create(:chat_message, messageable: conversation, user: french, content: 'Bonjour', created_at: 1.hour.ago)
      # translated into one language only, as the code does for participants of different languages
      Translation.create!(instance: message, from_lang: 'fr', fr: { 'content' => 'Bonjour' }, en: { 'content' => 'Hello' })

      lost = create(:chat_message, messageable: conversation, user: french, content: 'Sans traduction', created_at: 1.hour.ago)
      Translation.where(instance: lost).delete_all

      result = described_class.call

      expect(result.messages.missing).to eq 0
      expect(result.messages.total).to eq 0
      expect(result.sample_size).to eq 0
    end

    # a subquery under NOT (... AND ...) is read again for every message: over 30 s in production
    it 'are left out of the messages by an anti join' do
      plan = ActiveRecord::Base.connection.select_values(
        "EXPLAIN #{ChatMessage.unscoped.where.not(described_class::PRIVATE_CONVERSATION_MESSAGE).to_sql}"
      ).join("\n")

      expect(plan).to include('Anti Join')
      expect(plan).not_to include('SubPlan')
    end
  end

  describe '.probe' do
    let(:url) { TranslationServices::GoogleClient::ENDPOINT.to_s }

    around do |example|
      with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { example.run }
    end

    it 'is ok when the service translates' do
      stub_request(:post, url).to_return(body: { data: { translations: [{ translatedText: 'Hello' }] } }.to_json)

      expect(described_class.probe).to have_attributes(state: :ok, translated: 'Hello')
    end

    it 'tells when the key is refused' do
      stub_request(:post, url).to_return(status: 403, body: { error: { status: 'PERMISSION_DENIED', message: 'API key not valid' } }.to_json)

      probe = described_class.probe

      expect(probe.state).to eq :error
      expect(probe.message).to include('403', 'PERMISSION_DENIED')
    end

    it 'tells when the key is not set' do
      with_env('GOOGLE_TRANSLATE_API_KEY' => nil) do
        expect(described_class.probe).to have_attributes(state: :error)
        expect(described_class.probe.message).to include('GOOGLE_TRANSLATE_API_KEY')
      end
    end

    it 'tells when the service can not be reached' do
      stub_request(:post, url).to_timeout

      expect(described_class.probe).to have_attributes(state: :error)
      expect(described_class.probe.message).to include('pas joignable')
    end
  end
end
