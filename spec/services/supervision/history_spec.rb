require 'rails_helper'

describe Supervision::History do
  let(:now) { Time.zone.parse('2026-12-17 15:00') }
  let(:today) { now.to_date }

  let(:hour) { now.beginning_of_hour }

  # { day => value } of one indicator
  def values(source, metric)
    SupervisionMeasure.where(source: source.to_s, metric: metric.to_s).order(:day).pluck(:day, :value).to_h
  end

  # { hour => value } of one indicator
  def hourly(source, metric)
    SupervisionHourlyMeasure.where(source: source.to_s, metric: metric.to_s).order(:hour).pluck(:hour, :value).to_h
  end

  def push_result(other_failed:, queue_size:)
    lines = [
      Supervision::PushDashboard::Line.new(platform: 'iOS (APNs)', total: 10, delivered: 9 - other_failed, recipient_failed: 1, other_failed: other_failed, waiting: 0),
      Supervision::PushDashboard::Line.new(platform: 'Android (FCM)', total: 10, delivered: 10, recipient_failed: 0, other_failed: 0, waiting: 0)
    ]
    Supervision::PushDashboard::Result.new(lines: lines, queue_size: queue_size)
  end

  it 'has indicators for every analysis, the response times and the emails' do
    expect(described_class.sources).to match_array(Supervision::Snapshot.keys + %i(requests emails))
  end

  describe 'SMS: whole days' do
    around { |example| Timecop.freeze(now) { example.run } }

    def sms(status, at)
      SmsDelivery.create!(phone_number: '+33600000000', status: status, sms_type: 'welcome', provider: 'AWS', created_at: at)
    end

    it 'records each day of the window, today included, but not its first day (cut by the window)' do
      sms('Ok', now - 7.days + 1.hour) # first day of the window: only its last hours are in it
      sms('Ok', (today - 1).in_time_zone + 10.hours)
      sms('Sending Error', (today - 1).in_time_zone + 11.hours)
      sms('Ok', today.in_time_zone + 9.hours)

      described_class.record(:sms, Supervision::SmsDashboard.call(now: now), now: now)

      expect(values(:sms, :sent)).to eq(((today - 6)..today).to_h { |day| [day, 0.0] }.merge(today - 1 => 2.0, today => 1.0))
      expect(values(:sms, :failed)).to include(today - 1 => 1.0, today => 0.0)
      # no rate for a day without SMS
      expect(values(:sms, :failure_rate)).to eq(today - 1 => 50.0, today => 0.0)
    end
  end

  describe 'push: the value of the last computation of the day, or its peak' do
    it 'overwrites the values of the day, but keeps the highest queue' do
      described_class.record(:push, push_result(other_failed: 2, queue_size: 40), now: now - 2.hours)

      expect(values(:push, :failure_rate)).to eq(today => 10.0)
      expect(values(:push, :ios_failure_rate)).to eq(today => 20.0)
      expect(values(:push, :android_failure_rate)).to eq(today => 0.0)
      expect(values(:push, :recipient_failure_rate)).to eq(today => 5.0)

      described_class.record(:push, push_result(other_failed: 0, queue_size: 5), now: now)

      expect(values(:push, :failure_rate)).to eq(today => 0.0)
      expect(values(:push, :queue)).to eq(today => 40.0)
      expect(values(:push, :sent)).to eq(today => 20.0)
      expect(SupervisionMeasure.where(source: 'push', metric: 'queue').pick(:measured_at)).to eq now
    end

    it 'keeps the queue hour by hour, but not the indicators over 24 hours' do
      described_class.record(:push, push_result(other_failed: 2, queue_size: 40), now: now - 1.hour)
      described_class.record(:push, push_result(other_failed: 0, queue_size: 5), now: now)
      described_class.record(:push, push_result(other_failed: 0, queue_size: 9), now: now + 10.minutes)

      expect(hourly(:push, :queue)).to eq(hour - 1.hour => 40.0, hour => 9.0)
      expect(SupervisionHourlyMeasure.where(source: 'push').distinct.pluck(:metric)).to eq ['queue']
    end
  end

  it 'keeps the activity, the SMS, OpenAI and the emails by day only' do
    metric = Supervision::ActivityDashboard::Metric.new(key: :signups, counts: { today - 1 => 3 })
    described_class.record(:activity, Supervision::ActivityDashboard::Result.new(metrics: [metric], yesterday: today - 1), now: now)
    described_class.record(:sms, Supervision::SmsDashboard.call(now: now), now: now)
    described_class.record(:openai, Supervision::OpenaiDashboard.call(now: now), now: now)
    described_class.record(:emails, MailjetDashboardService::Result.new(rows: [], fetched_at: now), now: now)

    expect(SupervisionMeasure.distinct.pluck(:source)).to match_array %w(activity sms openai emails)
    expect(SupervisionHourlyMeasure.count).to eq 0
    expect(%i(activity sms openai emails).map { |source| described_class.hourly?(source) }).to all(be false)
  end

  it 'keeps what Salesforce still misses hour by hour' do
    described_class.record(:salesforce, Supervision::SalesforceDashboard::Result.new(total: 12, last_24h: 3), now: now)

    expect(hourly(:salesforce, :pending)).to eq(hour => 12.0)
    expect(hourly(:salesforce, :failed_24h)).to be_empty
  end

  it 'records the activity of every whole day of the analysis, zero included' do
    metric = Supervision::ActivityDashboard::Metric.new(key: :signups, counts: { today - 1 => 3, today - 3 => 1, today => 7 })
    result = Supervision::ActivityDashboard::Result.new(metrics: [metric], yesterday: today - 1)

    described_class.record(:activity, result, now: now)

    signups = values(:activity, :signups)
    expect(signups.size).to eq (Supervision::ActivityDashboard::WEEKS * 7) + 1
    expect(signups).to include(today - 1 => 3.0, today - 2 => 0.0, today - 3 => 1.0)
    expect(signups).not_to have_key(today) # still running
  end

  it 'records the response times of yesterday and today from the hourly counters' do
    $redis.flushdb
    Supervision::RequestTimings.flush!
    $redis.flushdb
    [[120, 200, now - 1.day], [130, 200, now - 1.day], [90, 200, now - 3.days], [40, 500, now]].each do |duration, status, at|
      Supervision::RequestTimings.record(controller: 'Api::V1::UsersController', action: 'show', duration: duration, status: status, now: at)
    end
    Supervision::RequestTimings.record(controller: 'Admin::UsersController', action: 'index', duration: 700, status: 200, now: now)
    Supervision::RequestTimings.flush!

    described_class.record_requests(now: now)

    expect(values(:requests, :api_requests)).to eq(today - 1 => 2.0, today => 1.0)
    expect(values(:requests, :api_mean)).to eq(today - 1 => 125.0, today => 40.0)
    expect(values(:requests, :api_p95)).to eq(today - 1 => 200.0, today => 50.0)
    expect(values(:requests, :api_errors)).to eq(today - 1 => 0.0, today => 100.0)
    expect(values(:requests, :admin_mean)).to eq(today => 700.0)
    expect(values(:requests, :admin_requests)).to eq(today - 1 => 0.0, today => 1.0)

    # and each of the last 48 hours
    expect(hourly(:requests, :api_requests).size).to eq 48
    expect(hourly(:requests, :api_requests)).to include(hour - 1.day => 2.0, hour - 1.hour => 0.0, hour => 1.0)
    expect(hourly(:requests, :api_mean)).to eq(hour - 1.day => 125.0, hour => 40.0)
    expect(hourly(:requests, :admin_p95)).to eq(hour => 750.0)
  end

  it 'counts the email campaigns that failed or went silent, outside the registry excepted' do
    row = ->(**attributes) { MailjetDashboardService::Row.new(name: 'x', last_run_total: 4, last_run_failed: 0, **attributes) }
    result = MailjetDashboardService::Result.new(
      rows: [row.call(last_run_failed: 1), row.call(silent: true), row.call, row.call(last_run_failed: 4, unregistered: true)],
      fetched_at: now
    )

    described_class.record(:emails, result, now: now)

    expect(values(:emails, :failing)).to eq(today => 1.0)
    expect(values(:emails, :silent)).to eq(today => 1.0)
  end

  describe 'the database: counters compared with the day before' do
    let(:reset) { Time.zone.parse('2026-11-01 08:00') }

    def record(at, reset_at: reset, **measures)
      counters = { table_hit_blocks: 900.0, table_read_blocks: 100.0, index_hit_blocks: 990.0, index_read_blocks: 10.0, xact_commit: 1_000, deadlocks: 0, temp_files: 5 }
      result = Supervision::DatabaseDashboard::Result.new(
        measures: counters.merge(measures).merge(stats_reset: reset_at, connections: 12, size_bytes: 2.gigabytes, xid_age: 1_000)
      )

      described_class.record(:database, result, now: at)
    end

    it 'shows the cumulated cache hit at once, and what happened during a day from the next day on' do
      record(now - 1.day)

      expect(values(:database, :table_cache)).to eq(today - 1 => 90.0)
      expect(values(:database, :index_cache)).to eq(today - 1 => 99.0)
      expect(values(:database, :table_cache_day)).to be_empty # no day before
      expect(values(:database, :size)).to eq(today - 1 => 2.gigabytes.to_f)

      record(now, table_hit_blocks: 1_890.0, table_read_blocks: 110.0, xact_commit: 1_500, deadlocks: 1)

      expect(values(:database, :table_cache_day)).to eq(today => 99.0)
      expect(values(:database, :index_cache_day)).to be_empty # no index read since the day before: no ratio
      expect(values(:database, :transactions_day)).to eq(today => 500.0)
      expect(values(:database, :deadlocks_day)).to eq(today => 1.0)
      expect(values(:database, :temp_files_day)).to eq(today => 0.0)
    end

    it 'compares nothing across a reset of the statistics' do
      record(now - 1.day)
      record(now, reset_at: now - 1.hour, table_hit_blocks: 10.0, table_read_blocks: 1.0)

      expect(values(:database, :table_cache_day)).to be_empty
      expect(values(:database, :transactions_day)).to be_empty
      expect(values(:database, :table_cache)).to include(today => be_within(0.01).of(90.91))
    end

    it 'compares nothing with a day that has no measure' do
      record(now - 2.days)
      record(now)

      expect(values(:database, :table_cache_day)).to be_empty
    end

    describe 'by hour' do
      it 'gives the cache hit, the transactions and the deadlocks of the hour' do
        record(now - 1.hour)
        record(now, table_hit_blocks: 1_890.0, table_read_blocks: 110.0, xact_commit: 1_500, deadlocks: 1)

        expect(hourly(:database, :table_cache_hour)).to eq(hour => 99.0)
        expect(hourly(:database, :transactions_hour)).to eq(hour => 500.0)
        expect(hourly(:database, :deadlocks_hour)).to eq(hour => 1.0)
        expect(hourly(:database, :temp_files_hour)).to eq(hour => 0.0)
        expect(hourly(:database, :connections)).to eq(hour - 1.hour => 12.0, hour => 12.0)
        expect(hourly(:database, :table_cache)).to be_empty # cumulative: by day only
      end

      it 'counts the transactions per hour when the computations are further apart' do
        record(now - 2.hours)
        record(now, xact_commit: 1_500)

        expect(hourly(:database, :transactions_hour)).to eq(hour => 250.0)
        expect(hourly(:database, :deadlocks_hour)).to eq(hour => 0.0)
      end

      it 'takes an earlier hour as reference when the last computation is too recent' do
        record(now - 70.minutes)
        record(now - 5.minutes, xact_commit: 1_100)
        record(now, xact_commit: 1_500)

        expect(hourly(:database, :transactions_hour)[hour]).to be_within(0.01).of(500 / (70 / 60.0))
      end

      it 'compares nothing across a reset, or with a computation too old' do
        record(now - 1.hour)
        record(now, reset_at: now - 10.minutes)
        record(now + 4.hours)

        expect(hourly(:database, :table_cache_hour)).to be_empty
        expect(hourly(:database, :transactions_hour)).to be_empty
      end
    end

    it 'reads the raw counters from the analysis of the database' do
      described_class.record(:database, Supervision::DatabaseDashboard.call, now: now)

      expect(SupervisionMeasure.where(source: 'database', day: today).pluck(:metric))
        .to include('table_cache', 'connections', 'size', 'xid_age', 'xact_commit', 'stats_reset', *described_class::DATABASE_COUNTERS.map(&:to_s))
    end
  end

  it 'deletes the hours older than 30 days' do
    SupervisionHourlyMeasure.insert_all([
      { source: 'push', metric: 'queue', hour: hour - 31.days, value: 1, measured_at: now },
      { source: 'push', metric: 'queue', hour: hour - 29.days, value: 2, measured_at: now }
    ])

    expect(described_class.purge(now: now)).to eq 1
    expect(SupervisionHourlyMeasure.pluck(:value)).to eq [2.0]
  end

  it 'never raises: an analysis must not be lost because of its history' do
    allow(SupervisionMeasure).to receive(:upsert_all).and_raise(ActiveRecord::StatementInvalid, 'relation does not exist')

    expect(described_class.record(:salesforce, Supervision::SalesforceDashboard.call(now: now), now: now)).to be_nil
    expect(described_class.record(:unknown, nil, now: now)).to be_nil
  end

  it 'does not stop the scheduled task when Redis is down' do
    allow($redis).to receive(:pipelined).and_raise(Redis::CannotConnectError)

    expect(described_class.record_requests(now: now)).to be_nil
  end

  describe '.for' do
    it 'gives each indicator shown, day by day, the most recent day first' do
      SupervisionMeasure.insert_all([
        { source: 'database', metric: 'table_cache', day: today, value: 92.36, measured_at: now },
        { source: 'database', metric: 'table_cache', day: today - 2, value: 92.4, measured_at: now },
        { source: 'database', metric: 'table_cache', day: today - 40, value: 80, measured_at: now }, # out of the window
        { source: 'database', metric: 'xact_commit', day: today, value: 1, measured_at: now }, # hidden
        { source: 'sms', metric: 'sent', day: today, value: 3, measured_at: now }
      ])

      table = described_class.for(:database, now: now)

      expect(table).not_to be_hourly
      expect(table.periods.first).to eq today
      expect(table.periods.size).to eq described_class::DAYS
      expect(table.since).to eq today - 2
      expect(table.series.map(&:key)).to eq(described_class::METRICS[:database].reject(&:hidden).select { |metric| metric.in?(:day) }.map(&:key))
      expect(table.series.find { |series| series.key == :table_cache }.measures).to eq(today => 92.36, today - 2 => 92.4)
      expect(table.series.find { |series| series.key == :table_cache }.latest).to eq 92.36
      expect(table).not_to be_empty
      expect(described_class.for(:push, now: now)).to be_empty
    end

    it 'gives the indicators by hour over the last 72 hours, for a page that has some' do
      SupervisionHourlyMeasure.insert_all([
        { source: 'database', metric: 'table_cache_hour', hour: hour, value: 97.5, measured_at: now },
        { source: 'database', metric: 'table_cache_hour', hour: hour - 5.hours, value: 98, measured_at: now },
        { source: 'database', metric: 'table_cache_hour', hour: hour - 80.hours, value: 90, measured_at: now }, # out of the window
        { source: 'database', metric: 'xact_commit', hour: hour, value: 1, measured_at: now } # hidden
      ])

      table = described_class.for(:database, by: :hour, now: now)
      series = table.series.find { |one| one.key == :table_cache_hour }

      expect(table).to be_hourly
      expect(table.periods.size).to eq described_class::HOURS
      expect(table.periods.first).to eq hour
      expect(table.series.map(&:key)).to eq %i(table_cache_hour index_cache_hour connections transactions_hour deadlocks_hour temp_files_hour)
      expect(series.measures).to eq(hour => 97.5, hour - 5.hours => 98.0)
      expect(series.measures.keys).to all(be_in(table.periods))
      expect(series.latest_at).to eq hour
      expect(described_class.for(:sms, by: :hour, now: now)).not_to be_hourly # no indicator by hour: by day
    end

    it 'gives nothing when the table can not be read' do
      allow(SupervisionMeasure).to receive(:where).and_raise(ActiveRecord::StatementInvalid, 'relation does not exist')

      expect(described_class.for(:sms)).to be_nil
    end
  end
end
