require 'rails_helper'

describe Supervision::Snapshot do
  let(:now) { Time.zone.parse('2026-12-15 10:00') }

  before do
    $redis.flushdb
    allow(Sidekiq::Queue).to receive(:new).with('translation').and_return(double(size: 0, latency: 0))
  end

  describe '.compute and .read' do
    it 'stores the result of the analysis, with its time and duration, and gives it back' do
      SmsDelivery.create!(phone_number: '+33600000000', status: 'Sending Error', sms_type: 'welcome', provider: 'AWS', created_at: 1.hour.ago)

      described_class.compute(:sms, now: now)
      entry = described_class.read(:sms)

      expect(entry.result).to be_a(Supervision::SmsDashboard::Result)
      expect(entry.result.last_24h_failed).to eq 1
      expect(entry.result.days.first).to be_a(Supervision::SmsDashboard::Day)
      expect(entry).to have_attributes(key: :sms, computed_at: now, ms: be_a(Integer), failed_at: nil, pending_since: nil)
      expect(entry).not_to be_failed
    end

    it 'keeps every analysis readable once stored' do
      described_class.keys.each { |key| described_class.compute(key, now: now) }

      described_class.keys.each do |key|
        expect(described_class.read(key).result).to be_a(described_class::DASHBOARDS.fetch(key).first::Result), key.to_s
      end
    end

    it 'writes the indicators of the day of every analysis into the history' do
      described_class.keys.each { |key| described_class.compute(key, now: now) }

      expect(SupervisionMeasure.distinct.pluck(:source)).to match_array(described_class.keys.map(&:to_s))
      expect(SupervisionMeasure.where(source: 'salesforce', metric: 'pending', day: now.to_date).pick(:value, :measured_at)).to eq [0.0, now]
    end

    it 'keeps the analysis when its history can not be written' do
      allow(SupervisionMeasure).to receive(:upsert_all).and_raise(ActiveRecord::StatementInvalid, 'relation does not exist')

      entry = described_class.compute(:salesforce, now: now)

      expect(entry).not_to be_failed
      expect(described_class.read(:salesforce).result).to be_a(Supervision::SalesforceDashboard::Result)
    end

    it 'keeps the previous result when a computation fails, and says why' do
      described_class.compute(:sms, now: now)
      allow(Supervision::SmsDashboard).to receive(:call).and_raise(Supervision::Error, 'analyse abandonnée : une requête a dépassé 30s')

      described_class.compute(:sms, now: now + 1.hour)
      entry = described_class.read(:sms)

      expect(entry).to be_failed
      expect(entry).to have_attributes(computed_at: now, failed_at: now + 1.hour, error: 'analyse abandonnée : une requête a dépassé 30s')
      expect(entry.result).to be_a(Supervision::SmsDashboard::Result)
    end

    it 'does not show the text of an unexpected error' do
      allow(Supervision::PushDashboard).to receive(:call).and_raise(NoMethodError, "undefined method for '+33612345678'")

      entry = described_class.compute(:push, now: now)

      expect(entry.error).to eq 'analyse impossible (NoMethodError)'
      expect(entry.result).to be_nil
    end

    it 'treats a snapshot it can not read (written by another version of the code) as missing' do
      stub_const('Supervision::ChangingResult', Struct.new(:a))
      $redis.set(format(described_class::KEY, :sms), Marshal.dump({ result: Supervision::ChangingResult.new(1), computed_at: now }))
      stub_const('Supervision::ChangingResult', Struct.new(:a, :b)) # its members changed
      Supervision.const_set(:GoneResult, Struct.new(:a))
      $redis.set(format(described_class::KEY, :push), Marshal.dump({ result: Supervision::GoneResult.new(1), computed_at: now }))
      Supervision.send(:remove_const, :GoneResult) # the class is gone
      $redis.set(format(described_class::KEY, :openai), 'not marshal')

      %i(sms push openai).each do |key|
        expect(described_class.read(key)).to have_attributes(key: key, result: nil, computed_at: nil)
        expect(described_class.read(key)).to be_due(now)
      end
    end

    it 'answers without a snapshot when Redis is down' do
      allow($redis).to receive(:mget).and_raise(Redis::CannotConnectError)

      expect(described_class.read(:sms)).to have_attributes(key: :sms, result: nil, pending_since: nil)
    end
  end

  describe 'Entry' do
    def entry(key, **attributes)
      described_class::Entry.new(key: key, **attributes)
    end

    it 'is due when never computed' do
      expect(entry(:sms)).to be_due(now)
      expect(entry(:sms)).not_to be_stale(now)
    end

    it 'is due hourly for what is read "now", and stale after 3 hours' do
      expect(entry(:sms, computed_at: now - 40.minutes)).not_to be_due(now)
      expect(entry(:sms, computed_at: now - 55.minutes)).to be_due(now)
      expect(entry(:sms, computed_at: now - 2.hours)).not_to be_stale(now)
      expect(entry(:sms, computed_at: now - 4.hours)).to be_stale(now)
    end

    it 'is due once a day for the activity, and stale when a day was missed' do
      expect(entry(:activity, computed_at: now.beginning_of_day + 5.minutes)).not_to be_due(now)
      expect(entry(:activity, computed_at: now.yesterday.change(hour: 23))).to be_due(now)
      expect(entry(:activity, computed_at: now - 25.hours)).not_to be_stale(now)
      expect(entry(:activity, computed_at: now - 27.hours)).to be_stale(now)
    end

    it 'counts a failed attempt, so that a failing analysis is not retried at each opening' do
      expect(entry(:sms, computed_at: now - 5.hours, failed_at: now - 10.minutes)).not_to be_due(now)
      expect(entry(:sms, failed_at: now - 10.minutes)).not_to be_due(now)
    end

    it 'is late when the computation asked for has not run for a while' do
      expect(entry(:sms, pending_since: now - 1.minute)).not_to be_late(now)
      expect(entry(:sms, pending_since: now - 5.minutes)).to be_late(now)
    end
  end

  describe '.request' do
    around { |example| Sidekiq::Testing.fake! { example.run } }

    before { SupervisionRefreshJob.clear }

    it 'asks the job once, until it has run' do
      expect(described_class.request(:sms)).to be true
      expect(described_class.request(:sms)).to be false

      expect(SupervisionRefreshJob.jobs.map { |job| job['args'] }).to eq [['sms']]
      expect(described_class.read(:sms).pending_since).to be_within(1.minute).of(Time.zone.now)

      SupervisionRefreshJob.drain

      expect(described_class.read(:sms)).to have_attributes(pending_since: nil, result: be_present)
      expect(described_class.request(:sms)).to be true
    end

    it 'refuses what is not an analysis' do
      expect { described_class.request(:requests) }.to raise_error(ArgumentError)
    end
  end

  describe '.fetch' do
    around { |example| Sidekiq::Testing.fake! { example.run } }

    before { SupervisionRefreshJob.clear }

    it 'asks for a computation when the snapshot is missing, and says it is pending' do
      entry = described_class.fetch(:sms)

      expect(entry).to have_attributes(result: nil, pending_since: be_present)
      expect(SupervisionRefreshJob.jobs.size).to eq 1
    end

    it 'gives the snapshot as it is when it is fresh' do
      described_class.compute(:sms)

      expect(described_class.fetch(:sms).result).to be_present
      expect(SupervisionRefreshJob.jobs).to be_empty
    end

    it 'gives the old snapshot at once, and asks for a new one, when it is due' do
      described_class.compute(:sms, now: 2.hours.ago)

      entry = described_class.fetch(:sms)

      expect(entry).to have_attributes(computed_at: be_within(1.second).of(2.hours.ago), pending_since: be_present)
      expect(SupervisionRefreshJob.jobs.size).to eq 1
    end
  end

  describe '.refresh_due' do
    it 'computes what is due only, unless forced, and yields each entry with its duration' do
      described_class.keys.each { |key| described_class.compute(key) }
      described_class.compute(:push, now: 2.hours.ago)

      yielded = []
      described_class.refresh_due { |entry, ms| yielded << [entry.key, ms.class] }

      expect(yielded).to eq [[:push, Integer]]
      expect(described_class.refresh_due(force: true).map(&:key)).to eq described_class.keys
    end
  end
end
