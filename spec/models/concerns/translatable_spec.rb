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

  describe 'languages_to_translate' do
    it { expect(build(:neighborhood).languages_to_translate).not_to be_empty }
    it { expect(build(:outing).languages_to_translate).not_to be_empty }
    it { expect(build(:chat_message, messageable: create(:neighborhood)).languages_to_translate).not_to be_empty }
    it { expect(build(:chat_message, messageable: create(:outing)).languages_to_translate).not_to be_empty }
  end

  describe 'private conversations' do
    let(:french) { create(:public_user, lang: 'fr') }
    let(:other_french) { create(:public_user, lang: 'fr') }
    let(:english) { create(:public_user, lang: 'en') }
    let(:ukrainian) { create(:public_user, lang: 'uk') }
    let(:portuguese) { create(:public_user, lang: 'pt') }

    def message_in conversation, author
      build(:chat_message, messageable: conversation, user: author, content: 'Bonjour')
    end

    context 'between users who read the same language' do
      let(:conversation) { create(:conversation, participants: [french, other_french]) }

      it 'are never sent to the service, but their row is saved (it triggers the notification)' do
        message = create(:chat_message, messageable: conversation, user: french, content: 'Bonjour')

        expect(message.languages_to_translate).to be_empty
        expect(TranslationServices::GoogleClient).not_to receive(:translate)

        ChatMessage.any_instance.stub(:translate_field!).and_call_original
        with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { message.translate! }
        ChatMessage.any_instance.stub(:translate_field!).and_return('foo')

        stored = Translation.find_by(instance: message)
        expect(stored.fr.content).to eq 'Bonjour'
        expect(stored.en.content).to be_nil
      end
    end

    context 'between users who read different languages' do
      let(:conversation) { create(:conversation, participants: [french, english]) }

      it 'are translated into the language of the other participant only' do
        message = message_in(conversation, french)

        expect(message.languages_to_translate).to eq [:en]
        expect(message_in(conversation, english).languages_to_translate).to eq [:fr]
      end

      it 'are enqueued' do
        expect(TranslatorJob).to receive(:perform_async).with('ChatMessage', anything).at_least(:once)

        create(:chat_message, messageable: conversation, user: french, content: 'Bonjour')
      end

      it 'send the text once, for that language, and store the others empty' do
        message = create(:chat_message, messageable: conversation, user: french, content: 'Bonjour')
        request = stub_request(:post, TranslationServices::GoogleClient::ENDPOINT.to_s)
          .with(body: { q: ['Bonjour'], target: 'en', format: 'text', source: 'fr' }.to_json)
          .to_return(body: { data: { translations: [{ translatedText: 'Hello' }] } }.to_json)
        ChatMessage.any_instance.stub(:translate_field!).and_call_original

        with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { message.translate! }

        stored = Translation.find_by(instance: message)
        expect(request).to have_been_requested.once
        expect(stored.fr.content).to eq 'Bonjour'
        expect(stored.en.content).to eq 'Hello'
        expect(stored.pl.content).to be_nil
        ChatMessage.any_instance.stub(:translate_field!).and_return('foo')
      end
    end

    context 'when the other participant reads a language the app does not translate' do
      let(:conversation) { create(:conversation, participants: [french, portuguese]) }

      it { expect(message_in(conversation, french).languages_to_translate).to be_empty }
    end

    it 'do not translate into the language of the author' do
      spanish = create(:public_user, lang: 'es')
      conversation = create(:conversation, participants: [english, spanish])

      expect(message_in(conversation, english).languages_to_translate).to eq [:es]
    end

    it 'are not translated for a participant who reads Ukrainian, which is not translated for now' do
      conversation = create(:conversation, participants: [french, ukrainian])

      expect(message_in(conversation, french).languages_to_translate).to be_empty
    end

    it 'count only the accepted participants' do
      conversation = create(:conversation, participants: [french, other_french])
      create(:join_request, joinable: conversation, user: english, status: :pending)

      expect(message_in(conversation, french).languages_to_translate).to be_empty
    end
  end

  describe 'languages' do
    it 'leave out German and Ukrainian for now' do
      expect(Translation::LANGUAGES).to eq [:fr, :en, :es, :pl, :ro, :ar]
      expect(create(:neighborhood, name: 'Foo', description: 'Bar').languages_to_translate).to eq [:en, :es, :pl, :ro, :ar]
    end
  end

  describe 'broadcasts' do
    let(:conversation) { create(:conversation, participants: [create(:public_user, lang: 'fr'), create(:public_user, lang: 'en')]) }
    let(:url) { TranslationServices::GoogleClient::ENDPOINT.to_s }

    around do |example|
      with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key') { example.run }
    end

    it 'are translated once for all the recipients of the same text' do
      request = stub_request(:post, url).to_return(body: { data: { translations: [{ translatedText: 'Hello' }] } }.to_json)
      first = build(:chat_message, messageable: conversation, user: conversation.members.first, content: 'Bonjour', message_type: 'broadcast')
      second = build(:chat_message, messageable: conversation, user: conversation.members.first, content: 'Bonjour', message_type: 'broadcast')

      expect(first.text_translation('Bonjour', :en)).to eq 'Hello'
      expect(second.text_translation('Bonjour', :en)).to eq 'Hello'
      expect(request).to have_been_requested.once
    end

    it 'do not memorize the other messages' do
      request = stub_request(:post, url).to_return(body: { data: { translations: [{ translatedText: 'Hello' }] } }.to_json)
      message = build(:chat_message, messageable: create(:neighborhood), content: 'Bonjour')

      2.times { message.text_translation('Bonjour', :en) }
      expect(request).to have_been_requested.twice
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

    it 'saves the original and no empty translation when it fails, then raises so that the job is retried' do
      stub_request(:post, url).to_return(status: 500, body: '{}')

      expect { translate! }.to raise_error(TranslationServices::GoogleClient::RequestFailed)

      stored = Translation.find_by(instance: record)
      expect(stored.fr.name).to eq 'Foo'
      expect(stored.en.name).to be_nil
      expect(Translation.text_presence(stored.en.name)).to be_nil
    end

    it 'saves the original and sends nothing without key' do
      expect(TranslationServices::GoogleClient).not_to receive(:translate)

      with_env('GOOGLE_TRANSLATE_API_KEY' => nil) { record.translate! }

      expect(Translation.find_by(instance: record).fr.name).to eq 'Foo'
    end

    it 'saves the original and sends nothing when the translations are disabled' do
      expect(TranslationServices::GoogleClient).not_to receive(:translate)

      with_env('GOOGLE_TRANSLATE_API_KEY' => 'test-key', 'DISABLE_TRANSLATIONS_ON_WRITE' => 'true') { record.translate! }

      expect(Translation.find_by(instance: record).fr.name).to eq 'Foo'
    end

    it 'does not send again a text that is already translated from the same source' do
      request = stub_request(:post, url).to_return do |req|
        body = JSON.parse(req.body)

        { body: { data: { translations: [{ translatedText: "#{body['q'].first}+#{body['target']}" }] } }.to_json }
      end

      translate!
      expect(request).to have_been_requested.times(5 * 2) # 5 target languages (the 6 of the app minus the author's), 2 fields

      record.update_columns(description: 'Baz')
      translate!
      expect(request).to have_been_requested.times(5 * 2 + 5) # only the description is sent again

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
