require 'rails_helper'

describe SalesforceSyncFailure do
  let(:error) { Restforce::ResponseError.new('DUPLICATE_VALUE: duplicate value found') }

  describe '.record!' do
    it 'keeps what failed and why' do
      described_class.record!('User', 12, 'upsert', error)

      expect(described_class.last).to have_attributes(
        record_type: 'User', record_id: 12, verb: 'upsert', error_class: 'Restforce::ResponseError',
        error_message: 'DUPLICATE_VALUE: duplicate value found', failures_count: 1
      )
    end

    it 'counts the failures of a same record on one line' do
      described_class.record!('User', 12, 'upsert', error)
      first = described_class.last.first_failed_at
      Timecop.travel(1.hour.from_now) do
        described_class.record!('User', 12, 'update', StandardError.new('autre'))
      end

      expect(described_class.count).to eq 1
      expect(described_class.last).to have_attributes(failures_count: 2, verb: 'update', error_message: 'autre')
      expect(described_class.last.first_failed_at).to be_within(1.second).of(first)
      expect(described_class.last.last_failed_at).to be > first
    end

    it 'truncates a long message' do
      described_class.record!('User', 1, 'upsert', StandardError.new('x' * 5_000))

      expect(described_class.last.error_message.length).to eq described_class::MESSAGE_LIMIT
    end

    it 'never raises: it must not hide the failure it reports' do
      allow(described_class).to receive(:find_or_initialize_by).and_raise(ActiveRecord::ConnectionNotEstablished)

      expect { described_class.record!('User', 1, 'upsert', error) }.not_to raise_error
    end
  end

  describe '.resolve' do
    it 'forgets the record once it is synchronized' do
      described_class.record!('User', 12, 'upsert', error)
      described_class.record!('User', 13, 'upsert', error)

      described_class.resolve('User', 12)

      expect(described_class.pluck(:record_id)).to eq [13]
    end
  end

  describe '#reason' do
    it 'drops what varies from a record to another' do
      failure = described_class.new(error_message: "FIELD_INTEGRITY_EXCEPTION: bad value 1234 for 0011t00000AbCdEfG\nsecond line")

      expect(failure.reason).to eq 'FIELD_INTEGRITY_EXCEPTION: bad value # for …'
    end
  end
end
