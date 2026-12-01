require 'rails_helper'

RSpec.describe NextSteps::Alert do
  before { allow(Sentry).to receive(:capture_message) }

  context 'when a papotage is scheduled and the segments are fresh' do
    before do
      create(:outing, online: true, title: 'Papotage solidaire', metadata: { starts_at: 3.days.from_now })
      create(:user_segment, segment_computed_at: 1.day.ago)
    end

    it 'sends nothing' do
      expect(described_class.call).to be_empty
      expect(Sentry).not_to have_received(:capture_message)
    end
  end

  it 'warns when no papotage is scheduled within 7 days' do
    create(:outing, online: true, title: 'Papotage solidaire', metadata: { starts_at: 10.days.from_now })
    create(:user_segment, segment_computed_at: 1.day.ago)

    expect(described_class.call).to eq(['no papotage is scheduled within 7 days'])
    expect(Sentry).to have_received(:capture_message).with('next_steps: no papotage is scheduled within 7 days', level: :warning)
  end

  it 'warns when the segments are more than 2 days old' do
    create(:outing, online: true, title: 'Papotage solidaire', metadata: { starts_at: 3.days.from_now })
    create(:user_segment, segment_computed_at: 3.days.ago)

    expect(described_class.call.first).to start_with('engagement segments were last computed at')
    expect(Sentry).to have_received(:capture_message).once
  end

  # 9.2: a skipped 9 o'clock run
  describe 'weekly sends' do
    let(:tuesday) { Time.zone.parse('2026-12-01 08:00 Europe/Paris') }

    before do
      create(:outing, online: true, title: 'Papotage solidaire', metadata: { starts_at: tuesday + 3.days })
      create(:user_segment, segment_computed_at: tuesday - 1.day)
    end

    it 'warns when the sends are on and Monday ended without any send' do
      with_env('NEXT_STEPS_NOTIFICATIONS_ENABLED' => 'true') do
        expect(described_class.call(now: tuesday)).to eq(['no weekly suggestion was sent on Monday 2026-11-30'])
      end
    end

    it 'says nothing once something was sent that Monday, while Monday is not over, or while the sends are off' do
      with_env('NEXT_STEPS_NOTIFICATIONS_ENABLED' => 'true') do
        expect(described_class.call(now: tuesday - 1.day)).to be_empty

        create(:next_step_notification, channel: 'planning', week_start: Date.new(2026, 11, 30))
        expect(described_class.call(now: tuesday)).to be_empty
      end

      NextStepNotification.delete_all
      with_env('NEXT_STEPS_NOTIFICATIONS_ENABLED' => nil) do
        expect(described_class.call(now: tuesday)).to be_empty
      end
    end
  end
end
