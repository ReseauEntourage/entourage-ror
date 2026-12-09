require 'rails_helper'

describe Supervision::OpenaiDashboard do
  let(:now) { Time.zone.parse('2026-12-04 12:00') }

  def request(module_type: 'matching', status: 'success', at: now - 1.hour, error: nil)
    # no after_commit: the request must not be run
    OpenaiRequest.insert_all([{
      instance_type: 'Entourage', instance_id: (OpenaiRequest.maximum(:id) || 0) + 1000 + rand(10_000), instance_class: 'Entourage',
      module_type: module_type, status: status, error: error, run_ends_at: (at if status), created_at: at, updated_at: at
    }])
  end

  subject(:result) { described_class.call(now: now) }

  it 'is idle without any request' do
    expect(result.state).to eq :idle
    expect(result.lines).to be_empty
  end

  it 'is ok when the requests succeed' do
    3.times { request }

    expect(result.state).to eq :ok
    expect(result.lines.first).to have_attributes(module_type: 'matching', total: 3, success: 3, error: 0, stuck: 0)
  end

  it 'is in error when nothing succeeds, with the cause' do
    3.times { request(status: 'error', error: 'Failure status failed') }
    request(status: 'error', error: 'No assistant found with id asst_1')

    expect(result.state).to eq :error
    expect(result.errors.map { |e| [e.message, e.count] }).to eq [['Failure status failed', 3], ['No assistant found with id asst_1', 1]]
  end

  it 'warns when some requests fail' do
    5.times { request }
    request(status: 'error', error: 'timeout')

    expect(result.state).to eq :warning
  end

  it 'reports the requests that never started as stuck' do
    request(module_type: 'offense', status: nil, at: now - 1.hour)
    request(module_type: 'offense', status: nil, at: now - 1.minute)
    3.times { request(module_type: 'offense') }

    expect(result.lines.first.stuck).to eq 1
    expect(result.state).to eq :warning
  end

  it 'lets the matchings wait for the hourly run before reporting them as stuck' do
    request(status: 'pending', at: now - 1.hour)
    request(status: 'pending', at: now - 3.hours)
    3.times { request }

    expect(result.lines.first.stuck).to eq 1
  end

  it 'counts a matching queued again after an edit from its last update' do
    OpenaiRequest.insert_all([{
      instance_type: 'Entourage', instance_id: 424_242, instance_class: 'Entourage', module_type: 'matching',
      status: 'pending', created_at: now - 3.days, updated_at: now - 5.minutes
    }])

    expect(result.lines.first.stuck).to eq 0
  end

  it 'reports each module on its own, the worst first' do
    3.times { request(module_type: 'matching') }
    3.times { request(module_type: 'offense', status: 'error', error: 'boom') }

    expect(result.lines.map { |l| [l.module_type, l.state] }).to eq [['offense', :error], ['matching', :ok]]
    expect(result.state).to eq :error
  end

  it 'finds the last success even when it is older than the window' do
    request(at: now - 20.days)
    request(status: 'error', error: 'boom')

    line = result.lines.first
    expect(line.last_success_at).to be_within(1.second).of(now - 20.days)
    expect(line.state).to eq :error
  end

  it 'tells whether the assistants are configured, without exposing the keys' do
    create(:openai_assistant, module_type: 'matching', api_key: 'sk-secret')
    create(:openai_assistant, module_type: 'offense', api_key: '')

    expect(result.assistants.map { |a| [a.module_type, a.api_key_present] }).to eq [['matching', true], ['offense', false]]
    expect(result.to_h.to_s).not_to include('sk-secret')
  end
end
