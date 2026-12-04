require 'rails_helper'

describe Supervision::SalesforceDashboard do
  let(:now) { Time.zone.parse('2026-12-04 12:00') }

  def failure(type: 'User', id: rand(1_000_000), error_class: 'Restforce::ResponseError', message: 'DUPLICATE_VALUE: duplicate value found', at: now - 1.hour)
    SalesforceSyncFailure.create!(
      record_type: type, record_id: id, verb: 'upsert', error_class: error_class, error_message: message,
      first_failed_at: at, last_failed_at: at
    )
  end

  subject(:result) { described_class.call(now: now) }

  it 'is ok when nothing failed' do
    expect(result.state).to eq :ok
    expect(result.total).to eq 0
  end

  it 'warns when some records could not be synchronized' do
    failure
    failure(type: 'Outing')

    expect(result.state).to eq :warning
    expect(result.total).to eq 2
    expect(result.by_type).to eq('User' => 1, 'Outing' => 1)
  end

  it 'is in error when many records failed within a day: one cause for all of them' do
    10.times { failure }
    failure(at: now - 3.days)

    expect(result.state).to eq :error
    expect(result.last_24h).to eq 10
  end

  it 'groups the failures by cause, whatever the ids in the message' do
    failure(message: "INVALID_FIELD: No such column Foo__c on 0011t00000AbCdEfG (row 12)\nmore")
    failure(message: "INVALID_FIELD: No such column Foo__c on 0011t00000ZzYyXxW (row 34)\nmore")
    failure(error_class: 'Faraday::TimeoutError', message: 'execution expired')

    expect(result.groups.map { |g| [g.error_class, g.count] }).to eq [['Restforce::ResponseError', 2], ['Faraday::TimeoutError', 1]]
    expect(result.groups.first.reason).to eq 'INVALID_FIELD: No such column Foo__c on … (row #)'
  end
end
