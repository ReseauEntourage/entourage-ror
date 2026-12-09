require 'rails_helper'

describe Supervision::RequestsDashboard do
  let(:now) { Time.zone.parse('2026-12-04 12:30') }

  before do
    $redis.flushdb
    Supervision::RequestTimings.flush!
    $redis.flushdb
  end

  def record(duration, count: 1, controller: 'Api::V1::UsersController', action: 'show', status: 200)
    count.times { Supervision::RequestTimings.record(controller: controller, action: action, duration: duration, status: status, now: now) }
    Supervision::RequestTimings.flush!
  end

  subject(:result) { described_class.call(now: now) }

  it 'is idle when nothing was measured' do
    expect(result.state).to eq :idle
    expect(result.summaries.map(&:kind)).to eq %w(api admin other)
  end

  it 'is ok when the requests are fast' do
    record(40, count: 30)

    expect(result.state).to eq :ok
    expect(result.summaries.first.stats.requests).to eq 30
  end

  it 'warns when the p95 is high, and is in error close to the 5 seconds limit' do
    record(40, count: 90)
    record(2_500, count: 10)

    expect(result.summaries.first.state).to eq :warning

    record(8_000, count: 100)

    expect(described_class.call(now: now).state).to eq :error
  end

  it 'is in error when many requests fail' do
    record(40, count: 90)
    record(40, count: 10, status: 500)

    expect(result.state).to eq :error
  end

  it 'only judges the api and the back-office' do
    record(8_000, count: 30, controller: 'MailjetController', action: 'event')

    expect(result.state).to eq :idle
  end

  it 'ranks the endpoints, ignoring those with too few requests' do
    record(1_500, count: 25, action: 'slow')
    record(30, count: 100, action: 'fast')
    record(9_000, count: 3, action: 'rare')

    expect(result.slowest.map(&:name)).to eq ['Api::V1::UsersController#slow', 'Api::V1::UsersController#fast']
    expect(result.busiest.first.name).to eq 'Api::V1::UsersController#slow'
  end

  it 'filters the endpoints by kind' do
    record(100, count: 25, action: 'api_action')
    record(100, count: 25, controller: 'Admin::UsersController', action: 'admin_action')

    expect(described_class.call(now: now, kind: 'admin').slowest.map(&:name)).to eq ['Admin::UsersController#admin_action']
    expect(described_class.call(now: now, kind: 'bogus').slowest.size).to eq 2
  end
end
