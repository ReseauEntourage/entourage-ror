require 'rails_helper'

describe Supervision::ActivityDashboard do
  # a Friday: yesterday is Thursday 2026-12-03, the reference is the 4 previous Thursdays
  let(:today) { Date.new(2026, 12, 4) }
  let(:yesterday) { today - 1 }
  let(:thursdays) { (1..4).map { |week| yesterday - 7 * week } }

  def at(date)
    date.in_time_zone.change(hour: 12)
  end

  def signups(date, count)
    count.times { create(:public_user, created_at: at(date)) }
  end

  subject(:result) { described_class.call(today: today) }

  def metric(key)
    result.metrics.find { |m| m.key == key }
  end

  it 'is ok when yesterday is in line with the same weekday of the previous weeks' do
    thursdays.each { |day| signups(day, 10) }
    signups(yesterday, 9)

    expect(metric(:signups)).to have_attributes(yesterday: 9, reference: 10.0, state: :ok, ratio: 90)
    expect(result.state).to eq :ok
  end

  it 'warns on a drop' do
    thursdays.each { |day| signups(day, 10) }
    signups(yesterday, 6)

    expect(metric(:signups).state).to eq :warning
  end

  it 'is in error on a collapse' do
    thursdays.each { |day| signups(day, 10) }
    signups(yesterday, 4)

    expect(metric(:signups).state).to eq :error
  end

  it 'is in error when nothing happened yesterday' do
    thursdays.each { |day| signups(day, 10) }

    expect(metric(:signups)).to have_attributes(yesterday: 0, state: :error)
    expect(result.state).to eq :error
  end

  it 'ignores a drop when the reference is too small to mean anything' do
    signups(thursdays.first, 2)

    expect(metric(:signups).state).to eq :ok
  end

  it 'counts per day, in Paris time' do
    create(:public_user, created_at: Time.zone.parse('2026-12-03 23:30')) # still the 3rd in Paris
    create(:public_user, created_at: Time.zone.parse('2026-12-04 00:10'))

    expect(metric(:signups).counts).to eq(Date.new(2026, 12, 3) => 1, Date.new(2026, 12, 4) => 1)
    expect(metric(:signups).today).to eq 1
  end

  it 'counts the text messages, the actions and the outings' do
    entourage = create(:entourage)
    create(:chat_message, messageable: entourage, created_at: at(yesterday))
    other = create(:chat_message, messageable: entourage, created_at: at(yesterday))
    ChatMessage.where(id: other.id).update_all(message_type: 'status_update')
    Entourage.where(id: entourage.id).update_all(created_at: at(yesterday))
    create(:outing, created_at: at(yesterday))

    expect(metric(:messages).yesterday).to eq 1
    expect(metric(:actions).yesterday).to eq 1
    expect(metric(:outings).yesterday).to eq 1
  end

  it 'lists the shown days, yesterday first (the current day is not over)' do
    expect(result.days.first).to eq yesterday
    expect(result.days.size).to eq described_class::SHOWN_DAYS
  end
end
