require 'rails_helper'

describe Supervision::RequestTimings do
  let(:now) { Time.zone.parse('2026-12-04 12:30') }

  before do
    $redis.flushdb
    described_class.flush! # whatever the other specs left in the buffer
    $redis.flushdb
  end

  # the counts are sent to Redis by flush!, every 10 seconds in production
  def record(duration, controller: 'Api::V1::UsersController', action: 'show', status: 200, db: 0, at: now, flush: true)
    described_class.record(controller: controller, action: action, duration: duration, db: db, status: status, now: at)
    described_class.flush! if flush
  end

  it 'classifies the controllers' do
    expect(described_class.kind('Api::V1::UsersController')).to eq 'api'
    expect(described_class.kind('Admin::UsersController')).to eq 'admin'
    expect(described_class.kind('OrganizationAdmin::UsersController')).to eq 'admin'
    expect(described_class.kind('MailjetController')).to eq 'other'
  end

  it 'puts a duration in its bucket' do
    expect(described_class.bucket(3)).to eq 0
    expect(described_class.bucket(5)).to eq 0
    expect(described_class.bucket(5.1)).to eq 1
    expect(described_class.bucket(250)).to eq 6
    expect(described_class.bucket(60_000)).to eq described_class::EDGES.size
  end

  it 'counts the requests per hour and kind' do
    record(40, db: 10)
    record(900, db: 600)
    record(60, controller: 'Admin::UsersController', action: 'index')

    api = described_class.hourly(hours: 1, now: now).first.last['api']
    admin = described_class.hourly(hours: 1, now: now).first.last['admin']

    expect(api).to have_attributes(requests: 2, total_ms: 940, db_ms: 610, errors: 0)
    expect(api.mean_ms).to eq 470
    expect(api.db_share).to eq 65
    expect(admin.requests).to eq 1
  end

  it 'counts the errors' do
    record(10)
    record(10, status: 500)
    record(10, status: nil)

    expect(described_class.hourly(hours: 1, now: now).first.last['api']).to have_attributes(requests: 3, errors: 2)
  end

  it 'reads percentiles as upper bounds' do
    95.times { record(40) }   # <= 50 ms
    4.times { record(400) }   # <= 500 ms
    record(20_000)            # above the last bucket

    stats = described_class.hourly(hours: 1, now: now).first.last['api']

    expect(stats.percentile(0.5)).to eq 50
    expect(stats.percentile(0.95)).to eq 50
    expect(stats.percentile(0.99)).to eq 500
    expect(stats.percentile(1.0)).to eq Float::INFINITY
    expect(described_class::Stats.empty.percentile(0.95)).to be_nil
  end

  it 'counts per endpoint, over several days' do
    record(100, action: 'show')
    record(300, action: 'show')
    record(50, action: 'index')
    record(200, action: 'show', at: now - 1.day)

    endpoints = described_class.endpoints(days: 2, now: now)

    expect(endpoints[['api', 'Api::V1::UsersController#show']]).to have_attributes(requests: 3, total_ms: 600)
    expect(endpoints[['api', 'Api::V1::UsersController#index']].requests).to eq 1
  end

  it 'keeps the hours apart' do
    record(10)
    record(10, at: now - 2.hours)

    hours = described_class.hourly(hours: 3, now: now)

    expect(hours.map { |_, kinds| kinds['api']&.requests.to_i }).to eq [1, 0, 1]
  end

  it 'expires the counters' do
    record(10)

    expect($redis.ttl(described_class.hour_key(now))).to be_between(1, described_class::HOURLY_TTL.to_i)
    expect($redis.ttl(described_class.day_key(now))).to be_between(1, described_class::DAILY_TTL.to_i)
  end

  it 'stores no URL, parameter or user' do
    record(10)

    expect($redis.hkeys(described_class.day_key(now)).join(' ')).not_to match(%r{/|\?|=})
  end

  it 'ignores the uptime pings' do
    record(1, controller: 'Api::V1::UptimesController', action: 'index')

    expect($redis.exists?(described_class.hour_key(now))).to be false
  end

  it 'can be switched off' do
    ENV['DISABLE_REQUEST_TIMINGS'] = 'true'
    record(10)

    expect($redis.exists?(described_class.hour_key(now))).to be false
  ensure
    ENV.delete('DISABLE_REQUEST_TIMINGS')
  end

  it 'does not touch the network while a request is measured' do
    expect(described_class).not_to receive(:client)

    described_class.record(controller: 'Api::V1::UsersController', action: 'show', duration: 10, status: 200, now: now)
  end

  it 'adds up the requests of a batch before sending them' do
    10.times { record(40, flush: false) }
    expect($redis.exists?(described_class.hour_key(now))).to be false

    described_class.flush!

    expect(described_class.hourly(hours: 1, now: now).first.last['api'].requests).to eq 10
  end

  it 'never breaks the request when Redis is down, and drops the batch' do
    allow(described_class).to receive(:client).and_raise(Redis::CannotConnectError)

    expect { record(10) }.not_to raise_error

    allow(described_class).to receive(:client).and_call_original
    described_class.flush!

    expect($redis.exists?(described_class.hour_key(now))).to be false
  end

  it 'is fed by the requests themselves' do
    ActiveSupport::Notifications.instrument('process_action.action_controller', controller: 'Api::V1::UsersController', action: 'show', status: 200, db_runtime: 5.0) do
      sleep 0.01
    end
    described_class.flush!

    stats = described_class.hourly(hours: 1).first.last['api']
    expect(stats).to have_attributes(requests: 1)
    expect(stats.total_ms).to be >= 10
  end
end
