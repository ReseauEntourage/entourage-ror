require 'rails_helper'

describe TranslationServices::GoogleClient do
  let(:url) { described_class::ENDPOINT.to_s }
  let(:client) { described_class.new(api_key: 'key') }

  it 'sends the key in a header, not in the url' do
    request = stub_request(:post, url)
      .with(headers: { 'X-Goog-Api-Key' => 'key', 'Content-Type' => 'application/json' })
      .to_return(body: { data: { translations: [{ translatedText: "Il l'a dit" }] } }.to_json)

    expect(client.translate("He said it", source: :en, target: :fr)).to eq("Il l'a dit")
    expect(request).to have_been_requested
    expect(WebMock).not_to have_requested(:post, /key=/)
  end

  it 'instruments the characters sent, never the text' do
    stub_request(:post, url).to_return(body: { data: { translations: [{ translatedText: 'Hello' }] } }.to_json)
    events = []
    subscription = ActiveSupport::Notifications.subscribe(described_class::INSTRUMENTATION) { |event| events << event.payload }

    client.translate('Bonjour', source: :fr, target: :en)

    expect(events).to eq [{ characters: 7, target: 'en' }]
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription)
  end

  it 'instruments a failed request with its error: it is not billed' do
    stub_request(:post, url).to_return(status: 429, body: { error: { status: 'RESOURCE_EXHAUSTED' } }.to_json)
    events = []
    subscription = ActiveSupport::Notifications.subscribe(described_class::INSTRUMENTATION) { |event| events << event.payload }

    expect { client.translate('Bonjour', source: :fr, target: :en) }.to raise_error(described_class::RequestFailed)
    expect(events.first).to include(characters: 7, exception: [described_class::RequestFailed.name, a_string_including('429')])
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription)
  end

  it 'raises without key' do
    expect { described_class.new(api_key: nil).translate('Foo', source: :fr, target: :en) }.to raise_error(described_class::Error, /GOOGLE_TRANSLATE_API_KEY/)
  end

  it 'raises the error of the service, without the text sent' do
    stub_request(:post, url).to_return(status: 400, body: { error: { status: 'INVALID_ARGUMENT', message: 'Invalid Value' } }.to_json)

    expect { client.translate('Texte privé', source: :fr, target: :xx) }.to raise_error(described_class::RequestFailed) { |error|
      expect(error.status).to eq 400
      expect(error.message).to include('INVALID_ARGUMENT')
      expect(error.message).not_to include('Texte privé')
    }
  end

  it 'raises when the answer is not json' do
    stub_request(:post, url).to_return(status: 502, body: '<html>Bad gateway</html>')

    expect { client.translate('Foo', source: :fr, target: :en) }.to raise_error(described_class::RequestFailed, /502/)
  end

  it 'raises when the service can not be reached' do
    stub_request(:post, url).to_timeout

    expect { client.translate('Foo', source: :fr, target: :en) }.to raise_error(described_class::RequestFailed, /unreachable/)
  end
end
