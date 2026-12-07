require 'rails_helper'

describe SlackServices::SupervisionAlert do
  let(:alert) { described_class.new(text: 'hello') }

  it 'reads its webhook from SLACK_SUPERVISION only' do
    stub_const('ENV', ENV.to_h.merge('SLACK_SUPERVISION' => '{"url":"https://hooks.slack.com/services/A","channel":"ops"}', 'SLACK_SIGNAL' => '{"url":"https://hooks.slack.com/services/B"}'))

    expect(alert.url).to eq('https://hooks.slack.com/services/A')
    expect(alert.payload_adds).to eq(username: 'Supervision', channel: 'ops')
    expect(described_class.configured?).to be(true)
  end

  it 'sends nothing without the variable, even when other Slack webhooks exist' do
    stub_const('ENV', ENV.to_h.merge('SLACK_SUPERVISION' => nil, 'SLACK_SIGNAL' => '{"url":"https://hooks.slack.com/services/B"}'))

    expect(Slack::Notifier).not_to receive(:new)
    expect(described_class.configured?).to be(false)
    expect(alert.notify).to be(false)
  end

  it 'does not send anything when the variable is not valid JSON' do
    stub_const('ENV', ENV.to_h.merge('SLACK_SUPERVISION' => 'https://hooks.slack.com/services/A'))

    expect(alert.notify).to be(false)
  end

  it 'posts with timeouts, so that a slow Slack can not hold the task' do
    stub_const('ENV', ENV.to_h.merge('SLACK_SUPERVISION' => '{"url":"https://hooks.slack.com/services/A"}'))
    notifier = double
    allow(alert).to receive(:notifier).and_return(notifier)

    expect(notifier).to receive(:ping).with(hash_including(text: 'hello', http_options: { open_timeout: 5, read_timeout: 10 }))
    expect(alert.notify).to be(true)
  end
end
