require 'rails_helper'

RSpec.describe NextStepNotification, type: :model do
  let(:user) { create(:user) }

  it 'belongs to a user, and optionally to the announced next step' do
    next_step = create(:next_step, user: user)

    expect(create(:next_step_notification, user: user, next_step: next_step).next_step).to eq(next_step)
    expect(create(:next_step_notification, user: user, channel: 'planning', next_step: nil)).to be_persisted
  end

  it 'refuses an unknown channel' do
    expect(build(:next_step_notification, user: user, channel: 'sms')).not_to be_valid
  end

  describe 'one send per channel and per week (2.3)' do
    let(:week_start) { Date.new(2026, 11, 30) }

    before { create(:next_step_notification, user: user, channel: 'email', week_start: week_start) }

    it 'refuses a second send of the same channel the same week, in the database' do
      expect {
        build(:next_step_notification, user: user, channel: 'email', week_start: week_start).save!(validate: false)
      }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it 'accepts another channel the same week, and the same channel the next week' do
      expect { create(:next_step_notification, user: user, channel: 'push', week_start: week_start) }.not_to raise_error
      expect { create(:next_step_notification, user: user, channel: 'email', week_start: week_start + 7) }.not_to raise_error
    end
  end

  describe '.week_start_for' do
    it 'is the Monday of the week, Paris time' do
      # Sunday 23:30 UTC is already Monday in Paris
      expect(described_class.week_start_for(Time.utc(2026, 11, 29, 23, 30))).to eq(Date.new(2026, 11, 30))
      expect(described_class.week_start_for(Time.utc(2026, 12, 6, 12))).to eq(Date.new(2026, 11, 30))
    end
  end
end
