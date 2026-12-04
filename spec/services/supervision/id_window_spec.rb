require 'rails_helper'

describe Supervision::IdWindow do
  let(:now) { Time.zone.parse('2026-12-04 12:00') }

  def delivery(created_at)
    SmsDelivery.create!(phone_number: '+33600000000', status: 'Ok', sms_type: 'welcome', provider: 'AWS', created_at: created_at)
  end

  it 'is nil when the table is empty' do
    expect(described_class.since(SmsDelivery, now - 1.day)).to be_nil
  end

  it 'is nil when nothing is recent enough' do
    delivery(now - 3.days)

    expect(described_class.since(SmsDelivery, now - 1.day)).to be_nil
  end

  it 'starts at the first row of the window, whatever the gaps between ids' do
    old = Array.new(5) { |i| delivery(now - 5.days + i.minutes) }
    SmsDelivery.where(id: old[1..3].map(&:id)).delete_all # holes in the ids
    recent = Array.new(3) { |i| delivery(now - 2.hours + i.minutes) }

    window = described_class.since(SmsDelivery, now - 1.day)

    expect(window.first_id).to eq recent.first.id
    expect(window.last_id).to eq recent.last.id
    expect(SmsDelivery.where(id: window.range).count).to eq 3
  end

  it 'covers the whole table when every row is in the window' do
    rows = Array.new(4) { |i| delivery(now - 3.hours + i.minutes) }

    window = described_class.since(SmsDelivery, now - 1.day)

    expect(window.range).to eq(rows.first.id..rows.last.id)
  end

  it 'caps the window to the most recent rows' do
    rows = Array.new(6) { |i| delivery(now - 3.hours + i.minutes) }

    window = described_class.since(SmsDelivery, now - 1.day, max_rows: 2)

    expect(window.range).to eq(rows[4].id..rows[5].id)
    expect(window.size).to eq 2
  end

  it 'considers a row without date as old' do
    User.unscoped.where(id: create(:public_user).id).update_all(created_at: nil)
    recent = create(:public_user, created_at: now - 1.hour)

    expect(described_class.since(User, now - 1.day).first_id).to eq recent.id
  end
end
