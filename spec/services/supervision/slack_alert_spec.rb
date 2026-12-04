require 'rails_helper'

describe Supervision::SlackAlert do
  let(:overview) { Supervision::Overview }
  let(:now) { Time.zone.local(2026, 12, 4, 10, 15) }
  let(:sent) { [] }

  def issue(source, state, label, detail: 'x@example.org +33612345678')
    overview::Issue.new(source: source, state: state, label: label, detail: detail, path: "/super_admin/supervision/#{source.downcase}")
  end

  def run(*issues, at: now)
    result = overview::Result.new(issues: issues, sources: [], fetched_at: at)
    described_class.call(result, now: at)
  end

  before do
    stub_const('ENV', ENV.to_h.merge('SLACK_SUPERVISION' => '{"url":"https://hooks.slack.com/services/T/B/X","channel":"supervision"}', 'ADMIN_HOST' => 'admin.example.org'))
    notifier = double
    allow(notifier).to receive(:ping) { |payload| sent << payload }
    allow_any_instance_of(SlackServices::SupervisionAlert).to receive(:notifier).and_return(notifier)
    $redis.flushdb
  end

  it 'does nothing and remembers nothing without SLACK_SUPERVISION' do
    stub_const('ENV', ENV.to_h.merge('SLACK_SUPERVISION' => nil))

    expect(run(issue('SMS', :error, 'SMS'))).to eq(:disabled)
    expect(sent).to be_empty
    expect($redis.get(described_class::STATE_KEY)).to be_nil
  end

  it 'tells a new red indicator at once, with its label and a link, and nothing else' do
    expect(run(issue('SMS', :error, 'SMS'), at: now.change(hour: 8))).to eq(:sent)

    text = sent.last[:text]
    expect(text).to include('1 nouveau problème à traiter', 'SMS', 'https://admin.example.org/super_admin/supervision/sms')
    expect(text).not_to include('example.org +33', '@', '612345678')
    expect(sent.last).to include(username: 'Supervision', channel: 'supervision')
  end

  it 'does not repeat a red indicator that is still red' do
    run(issue('SMS', :error, 'SMS'), at: now.change(hour: 8))

    expect(run(issue('SMS', :error, 'SMS'), at: now.change(hour: 8, min: 45))).to eq(:unchanged)
    expect(sent.size).to eq(1)
  end

  it 'does not tell a yellow indicator at once but in the daily recap' do
    expect(run(issue('Push', :warning, 'Push'), at: now.change(hour: 8))).to eq(:unchanged)
    expect(sent).to be_empty

    expect(run(issue('Push', :warning, 'Push'))).to eq(:sent)
    expect(sent.last[:text]).to include('Récapitulatif du jour', '1 indicateur à surveiller', ':large_yellow_circle:', 'Push')
  end

  it 'sends the recap once a day, a green check when nothing is open' do
    expect(run(at: now.change(hour: 8))).to eq(:unchanged)
    expect(run).to eq(:sent)
    expect(sent.last[:text]).to include('rien à signaler')

    expect(run(at: now.change(hour: 11))).to eq(:unchanged)
    expect(run(at: now + 1.day)).to eq(:sent)
    expect(sent.size).to eq(2)
  end

  it 'tells when a red indicator is solved, and when it is only yellow now' do
    run(issue('SMS', :error, 'SMS'), issue('Push', :error, 'Push'), at: now.change(hour: 8))

    expect(run(issue('Push', :warning, 'Push'), at: now.change(hour: 8, min: 50))).to eq(:sent)

    text = sent.last[:text]
    expect(text).to include('2 problèmes résolus', '• SMS')
    expect(text).to include('• Push (encore à surveiller)')
    expect(run(at: now.change(hour: 8, min: 55))).to eq(:unchanged)
  end

  it 'tells a red indicator again when it comes back' do
    run(issue('SMS', :error, 'SMS'), at: now.change(hour: 8))
    run(at: now.change(hour: 8, min: 20))
    run(issue('SMS', :error, 'SMS'), at: now.change(hour: 8, min: 40))

    expect(sent.size).to eq(3)
    expect(sent.last[:text]).to include('nouveau problème')
  end

  it 'tells a yellow indicator that gets red' do
    run(issue('SMS', :warning, 'SMS'), at: now.change(hour: 8))

    expect(run(issue('SMS', :error, 'SMS'), at: now.change(hour: 8, min: 30))).to eq(:sent)
  end

  describe 'a source that can not be analyzed' do
    let(:failing) { issue('Base de données', :warning, 'Analyse impossible') }

    it 'is told once, at the third run in a row, and resolved when it is back' do
      expect(run(failing, at: now.change(hour: 5))).to eq(:unchanged)
      expect(run(failing, at: now.change(hour: 6))).to eq(:unchanged)
      expect(run(failing, at: now.change(hour: 7))).to eq(:sent)
      expect(sent.last[:text]).to include('Analyse impossible : Base de données')
      expect(run(failing, at: now.change(hour: 8))).to eq(:unchanged)

      expect(run(at: now.change(hour: 8, min: 30))).to eq(:sent)
      expect(sent.last[:text]).to include('1 problème résolu', 'Analyse impossible : Base de données')
    end

    it 'does not count runs that are not in a row' do
      run(failing, at: now.change(hour: 5))
      run(failing, at: now.change(hour: 6))
      run(at: now.change(hour: 7))

      expect(run(failing, at: now.change(hour: 8))).to eq(:unchanged)
    end
  end

  it 'escapes what Slack would read as markup' do
    run(issue('Emails', :error, 'Campagne <b>Bienvenue & [co]</b>'), at: now.change(hour: 8))

    expect(sent.last[:text]).to include('Campagne &lt;b&gt;Bienvenue &amp; (co)&lt;/b&gt;')
  end

  describe 'when Slack can not be reached' do
    it 'keeps the previous state, so that the next run tells it, and does not raise' do
      allow_any_instance_of(SlackServices::SupervisionAlert).to receive(:notify).and_raise(Errno::ECONNREFUSED)

      expect(run(issue('SMS', :error, 'SMS'), at: now.change(hour: 8))).to eq(:failed)
      expect($redis.get(described_class::STATE_KEY)).to be_nil

      allow_any_instance_of(SlackServices::SupervisionAlert).to receive(:notify).and_call_original
      expect(run(issue('SMS', :error, 'SMS'), at: now.change(hour: 9))).to eq(:sent)
    end
  end
end
