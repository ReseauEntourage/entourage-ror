require 'rails_helper'

describe TranslationServices::Backfill do
  let(:author) { create(:public_user, lang: 'fr') }
  let(:old) { 1.month.ago }
  let(:sent) { [] }
  let(:notified) { [] }
  let(:output) { StringIO.new }
  let(:url) { TranslationServices::GoogleClient::ENDPOINT.to_s }
  let(:answer) do
    lambda do |request|
      body = JSON.parse(request.body)
      sent << [body['q'].first, body['target']]
      { status: 200, body: { data: { translations: [{ translatedText: "#{body['q'].first}+#{body['target']}" }] } }.to_json }
    end
  end

  before do
    # rails_helper stubs the translation of every record
    [ChatMessage, Entourage, Neighborhood].each { |klass| klass.any_instance.stub(:translate_field!).and_call_original }
    allow(TranslationServices::GoogleClient).to receive(:api_key).and_return('key')
    stub_request(:post, url).to_return { |request| answer.call(request) }
    allow(PushNotificationTriggerJob).to receive(:perform_later) { |*args| notified << args.first(3) }

    # Backlog reads in a READ ONLY transaction: inside the transaction of a spec, the whole spec would stay read only
    allow(ActiveRecord::Base.connection).to receive(:execute).and_call_original
    allow(ActiveRecord::Base.connection).to receive(:execute).with('SET TRANSACTION READ ONLY')
  end

  # a text of the months when the translation failed: no translation row
  def untranslated record
    Translation.where(instance: record).delete_all
    sent.clear
    notified.clear
    record
  end

  def backfill **options
    described_class.new(from: 1.year.ago, threads: 2, output: output, **options)
  end

  def translation_of record, lang, field = :content
    Translation.where(instance: record).order(:id).first&.with_lang(lang)&.[](field.to_s)
  end

  def group_message content: 'Salut', created_at: old
    untranslated(create(:chat_message, messageable: create(:neighborhood), user: author, content: content, created_at: created_at))
  end

  it 'faces a real trap: creating the translation row of a message notifies it' do
    message = group_message

    Translation.create!(instance: message, from_lang: 'fr')

    expect(notified).to include(['ChatMessage', :create, message.id])
  end

  describe '#dry_run' do
    it 'reports what would be sent, and sends and writes nothing' do
      message = group_message

      rows = backfill.dry_run

      expect(rows.map(&:id)).to eq [message.id]
      expect(output.string).to include('ChatMessage/Neighborhood', '1 textes', '15 car.', 'À blanc')
      expect(sent).to be_empty
      expect(Translation.where(instance: message)).to be_empty
    end

    it 'says how far the cap goes, the most recent first' do
      group_message(content: 'Ancien', created_at: 2.months.ago)
      group_message(content: 'Salut', created_at: 1.month.ago)

      backfill(max_characters: 20).dry_run

      expect(output.string).to include('Plafond de 20 car. : environ 1 textes sur 2')
    end
  end

  describe '#call' do
    it 'translates a group message without row into the languages of the app but the author one, without notifying it' do
      message = group_message

      result = backfill.call

      expect(sent).to match_array([%w[Salut en], %w[Salut es], %w[Salut ar]])
      expect(translation_of(message, :en)).to eq 'Salut+en'
      expect(translation_of(message, :fr)).to eq 'Salut'
      expect(notified).to be_empty
      expect(result).to include(translated: 1, sent: 15, stop: nil)
    end

    it 'would notify it, from its thread, if the observer were not disabled (control)' do
      message = group_message
      allow(Translation.observers).to receive(:disable).and_yield

      backfill.call

      expect(notified).to include(['ChatMessage', :create, message.id])
    end

    it 'restores the observer after the run' do
      group_message
      backfill.call
      other = group_message(content: 'Re')

      Translation.create!(instance: other, from_lang: 'fr')

      expect(notified).to include(['ChatMessage', :create, other.id])
    end

    it 'sends only the languages that are blank in an existing row, and nothing on a second run' do
      message = group_message
      Translation.create!(instance: message, from_lang: 'fr', fr: { 'content' => 'Salut' }, en: { 'content' => 'Hi' }, es: { 'content' => '' })

      backfill.call
      expect(sent).to match_array([%w[Salut es], %w[Salut ar]])
      expect(translation_of(message, :en)).to eq 'Hi'

      sent.clear
      expect(backfill.call).to include(translated: 0, sent: 0)
      expect(sent).to be_empty
    end

    it 'leaves the texts of the last day, even when asked for, and those before from' do
      recent = group_message(content: 'Neuf', created_at: 2.hours.ago)
      ancient = group_message(content: 'Vieux', created_at: 2.years.ago)

      backfill(to: Time.current).call

      expect(sent).to be_empty
      expect(Translation.where(instance: [recent, ancient])).to be_empty
    end

    it 'translates the actions and the neighborhoods, field by field' do
      action = untranslated(create(:entourage, user: author, title: 'Titre', description: 'Desc', created_at: old))
      neighborhood = untranslated(create(:neighborhood, user: author, name: 'Nom', description: '<p>Bonjour</p>', created_at: old))

      backfill.call

      expect(translation_of(action, :es, :title)).to eq 'Titre+es'
      expect(translation_of(action, :ar, :description)).to eq 'Desc+ar'
      expect(translation_of(neighborhood, :en, :description)).to eq '<p>Bonjour+en</p>'
      expect(notified).to be_empty
    end

    it 'translates a private conversation only between different languages, into the language of the other' do
      english = create(:public_user, lang: 'en')
      same = untranslated(create(:chat_message, messageable: create(:conversation, participants: [author, create(:public_user, lang: 'fr')]), user: author, content: 'Secret', created_at: old))
      mixed = untranslated(create(:chat_message, messageable: create(:conversation, participants: [author, english]), user: author, content: 'Bonjour', created_at: old))

      backfill.call

      expect(sent).to eq [%w[Bonjour en]]
      expect(Translation.where(instance: same)).to be_empty
      expect(translation_of(mixed, :en)).to eq 'Bonjour+en'
    end

    it 'stops at the cap of characters sent, the most recent first' do
      older = group_message(content: 'Ancien', created_at: 2.months.ago)
      message = group_message

      result = backfill(max_characters: 1, threads: 1).call

      expect(translation_of(message, :en)).to eq 'Salut+en'
      expect(Translation.where(instance: older)).to be_empty
      expect(result[:stop]).to include('plafond de 1 car. atteint')
    end

    it 'stops on a refused key, without retrying, and restores the observer' do
      group_message
      stub_request(:post, url).to_return(status: 403, body: { error: { status: 'PERMISSION_DENIED', message: 'refused' } }.to_json)

      result = backfill.call

      expect(result).to include(resume: 1, sent: 0)
      expect(result[:stop]).to include('Cloud Translation HTTP 403')
      expect(notified).to be_empty
      expect(Translation.observers.disabled_for?(PushNotificationTriggerObserver.instance)).to be false
    end

    it 'waits and tries again on a quota error, then goes on' do
      message = group_message
      calls = 0
      stub_request(:post, url).to_return do |request|
        calls += 1
        calls == 1 ? { status: 429, body: { error: { status: 'RESOURCE_EXHAUSTED' } }.to_json } : answer.call(request)
      end
      allow_any_instance_of(described_class).to receive(:sleep)

      result = backfill(threads: 1).call

      expect(translation_of(message, :ar)).to eq 'Salut+ar'
      expect(result).to include(translated: 1, sent: 15, stop: nil)
    end

    it 'stops when the quota error lasts, keeping what was translated' do
      message = group_message
      calls = 0
      stub_request(:post, url).to_return do |request|
        calls += 1
        calls == 1 ? answer.call(request) : { status: 429, body: { error: { status: 'RESOURCE_EXHAUSTED' } }.to_json }
      end
      allow_any_instance_of(described_class).to receive(:sleep)

      result = backfill(threads: 1).call

      # the languages are translated in the order of Translation::LANGUAGES: en passed, es did not
      expect(translation_of(message, :en)).to eq 'Salut+en'
      expect(translation_of(message, :es)).to be_nil
      expect(result).to include(resume: 1)
      expect(result[:stop]).to include('429')
    end

    it 'does nothing when the translations are disabled on write' do
      group_message
      allow(Translation).to receive(:disable_on_write?).and_return(true)

      expect(backfill.call[:stop]).to include('DISABLE_TRANSLATIONS_ON_WRITE')
      expect(sent).to be_empty
    end
  end
end
