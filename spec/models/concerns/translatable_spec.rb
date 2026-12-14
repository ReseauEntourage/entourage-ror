require 'rails_helper'

def normalize_html(html)
  Nokogiri::HTML.fragment(html).to_html
end

describe Translatable do
  describe 'translate_field!' do
    let(:subject) { record.translate! }
    let(:translation) { Translation.find_or_initialize_by(instance: record) }

    around do |example|
      with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { example.run }
    end

    before {
      [ChatMessage, Entourage, Neighborhood].each do |klass|
        klass.any_instance.stub(:translate_field!).and_call_original
      end

      Translation::LANGUAGES.each do |lang|
        [Neighborhood, Entourage, ChatMessage].each do |klass|
          klass.any_instance.stub(:text_translation).with('Foo', lang) { "Foo+#{lang}" }
          klass.any_instance.stub(:text_translation).with('Bar', lang) { "Bar+#{lang}" }
        end
      end
    }

    after {
      [ChatMessage, Entourage, Neighborhood].each do |klass|
        klass.any_instance.stub(:translate_field!).and_return('foo')
      end
    }

    context 'neighborhood' do
      let(:record) { create(:neighborhood, name: 'Foo', description: 'Bar') }

      context 'good translation_key' do
        it { expect(subject).to eq(true) }
        it { expect { subject }.to change { Translation.count }.by(1) }
      end

      context 'translations with correct translation_key' do
        before { subject }

        it { expect(translation).to be_a(Translation) }
        it { expect(translation.fr.name).to eq('Foo') }
        it { expect(translation.en.name).to eq('Foo+en') }
        it { expect(translation.instance_type).to eq('Neighborhood') }
      end
    end

    context 'outing' do
      let(:record) { create(:outing, title: 'Foo', description: 'Bar') }

      context 'translations with correct translation_key' do
        before { subject }

        it { expect(translation).to be_a(Translation) }
        it { expect(translation.fr.title).to eq('Foo') }
        it { expect(translation.en.title).to eq('Foo+en') }
        it { expect(translation.instance_type).to eq('Entourage') }
      end
    end

    context 'chat_message' do
      let(:outing) { create(:outing, title: 'Foo', description: 'Bar') }
      let(:record) { create(:chat_message, messageable: outing, content: 'Foo') }

      context 'translations with correct translation_key' do
        before { subject }

        it { expect(translation).to be_a(Translation) }
        it { expect(translation.fr.content).to eq('Foo') }
        it { expect(translation.en.content).to eq('Foo+en') }
        it { expect(translation.instance_type).to eq('ChatMessage') }
      end
    end
  end

  describe 'text_translation' do
    let(:url) { TranslationServices::GoogleClient::ENDPOINT.to_s }
    let(:record) { create(:neighborhood, name: 'Foo', description: 'Bar') }

    around do |example|
      with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { example.run }
    end

    before { User.any_instance.stub(:lang) { :fr } }

    it 'asks the service for plain text, from the language of the author' do
      request = stub_request(:post, url)
        .with(headers: { 'X-Goog-Api-Key' => 'test-key' }, body: { q: ['Foofr'], target: 'en', format: 'text', source: 'fr' }.to_json)
        .to_return(body: { data: { translations: [{ translatedText: 'Fooen' }] } }.to_json)

      expect(record.text_translation('Foofr', :en)).to eq('Fooen')
      expect(request).to have_been_requested
    end

    it 'lets the service detect a language that is not one of the app' do
      User.any_instance.stub(:lang) { :pt }
      record = create(:neighborhood, name: 'Foo', description: 'Bar')
      request = stub_request(:post, url)
        .with { |req| !JSON.parse(req.body).key?('source') }
        .to_return(body: { data: { translations: [{ translatedText: 'Fooen' }] } }.to_json)

      expect(record.text_translation('Foopt', :en)).to eq('Fooen')
      expect(request).to have_been_requested
    end

    it 'raises when the service fails, so that the job is retried and nothing is stored' do
      stub_request(:post, url).to_return(status: 429, body: { error: { status: 'RESOURCE_EXHAUSTED', message: 'Quota' } }.to_json)

      expect { record.text_translation('Foofr', :en) }.to raise_error(TranslationServices::GoogleClient::RequestFailed, /RESOURCE_EXHAUSTED/)
    end
  end

  describe 'translatable?' do
    it { expect(build(:neighborhood)).to be_translatable }
    it { expect(build(:outing)).to be_translatable }
    it { expect(build(:chat_message, messageable: create(:neighborhood))).to be_translatable }
    it { expect(build(:chat_message, messageable: create(:outing))).to be_translatable }

    it 'is false for a message of a private conversation' do
      conversation = create(:conversation)

      expect(build(:chat_message, messageable: conversation)).not_to be_translatable
    end
  end

  describe 'private conversations' do
    around do |example|
      with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { example.run }
    end

    it 'never reach the service, nor the queue' do
      conversation = create(:conversation)
      message = create(:chat_message, messageable: conversation, content: 'Secret')

      expect(TranslatorJob).not_to receive(:perform_async)
      expect(TranslationServices::GoogleClient).not_to receive(:translate)

      TranslationObserver.instance.after_commit(message)
      message.translate!
      expect(Translation.where(instance: message)).to be_empty
    end
  end

  describe 'translate! with the service' do
    let(:url) { TranslationServices::GoogleClient::ENDPOINT.to_s }
    # created without key, so that creating it does not translate it: the examples call translate! themselves
    let!(:record) { create(:neighborhood, name: 'Foo', description: 'Bar') }

    def translate!
      with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { record.translate! }
    end

    before do
      [ChatMessage, Entourage, Neighborhood].each { |klass| klass.any_instance.stub(:translate_field!).and_call_original }
    end

    after do
      [ChatMessage, Entourage, Neighborhood].each { |klass| klass.any_instance.stub(:translate_field!).and_return('foo') }
    end

    it 'stores nothing instead of empty translations when it fails' do
      stub_request(:post, url).to_return(status: 500, body: '{}')

      expect { translate! }.to raise_error(TranslationServices::GoogleClient::RequestFailed)
      expect(Translation.where(instance: record)).to be_empty
    end

    it 'does nothing without key' do
      expect(TranslationServices::GoogleClient).not_to receive(:translate)

      with_env('GOOGLE_TRANSLATE_API_KEY' => nil) { record.translate! }
    end

    it 'does not send again a text that is already translated from the same source' do
      request = stub_request(:post, url).to_return do |req|
        body = JSON.parse(req.body)

        { body: { data: { translations: [{ translatedText: "#{body['q'].first}+#{body['target']}" }] } }.to_json }
      end

      translate!
      expect(request).to have_been_requested.times(7 * 2) # 7 target languages, 2 fields

      record.update_columns(description: 'Baz')
      translate!
      expect(request).to have_been_requested.times(7 * 2 + 7) # only the description is sent again

      expect(Translation.find_by(instance: record).en.name).to eq('Foo+en')
      expect(Translation.find_by(instance: record).en.description).to eq('Baz+en')
    end
  end

  describe 'html_translation' do
    before do
      User.any_instance.stub(:lang) { :fr }

      allow_any_instance_of(Neighborhood).to receive(:text_translation) do |_, text, _|
        case text
        when 'Bonjour, comment allez-vous ?' then 'Hello, how are you?'
        when 'ma maison' then 'my home'
        when 'Salut' then 'Hi'
        when 'Ceci est un test' then 'This is a test'
        else text
        end
      end
    end

    let(:subject) { record.html_translation(input_html, :en) }
    let(:record) { create(:neighborhood, name: 'Foo', description: 'Bar') }

    context 'traduit uniquement le texte et conserve la structure HTML' do
      let(:input_html) { '<p dir="ltr">Bonjour, comment allez-vous ?</p><a  href="https://google.com">ma maison</a>' }
      let(:expected_html) { '<p dir="ltr">Hello, how are you?</p><a  href="https://google.com">my home</a>' }

      it { expect(normalize_html(subject)).to eq(normalize_html(expected_html)) }
    end

    context 'gère les balises imbriquées' do
      let(:input_html) { '<div><p>Salut</p><span>Ceci est un test</span></div>' }
      let(:expected_html) { '<div><p>Hi</p><span>This is a test</span></div>' }

      it { expect(normalize_html(subject)).to eq(normalize_html(expected_html)) }
    end

    context 'ne modifie pas les liens et les attributs' do
      let(:input_html) { '<a href="https://google.com" title="Lien">ma maison</a>' }
      let(:expected_html) { '<a href="https://google.com" title="Lien">my home</a>' }

      it { expect(normalize_html(subject)).to eq(normalize_html(expected_html)) }
    end

    context 'gère le texte sans HTML' do
      let(:input_html) { 'Bonjour, comment allez-vous ?' }
      let(:expected_html) { 'Hello, how are you?' }

      it { expect(normalize_html(subject)).to eq(normalize_html(expected_html)) }
    end

    context 'ignore le contenu vide' do
      let(:input_html) { '<p></p><span>   </span>' }
      let(:expected_html) { '<p></p><span>   </span>' }

      it { expect(normalize_html(subject)).to eq(normalize_html(expected_html)) }
    end
  end
end
