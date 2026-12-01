require 'rails_helper'

RSpec.describe NextSteps::Notifications::Eligibility do
  let(:now) { Time.zone.parse('2026-11-30 09:00') }

  def eligible? user
    described_class.eligible?(user, now: now)
  end

  # « Cible des envois » (3.1)
  context 'with the final target of 180 days' do
    around { |example| with_env('NEXT_STEPS_NOTIFICATIONS_MAX_INACTIVE_DAYS' => '180') { example.run } }

    it 'includes a Dormant user signed in 120 days ago' do
      expect(eligible?(create(:user, last_sign_in_at: now - 120.days))).to be true
    end

    it 'leaves out a user not signed in for 200 days' do
      expect(eligible?(create(:user, last_sign_in_at: now - 200.days))).to be false
    end

    it 'leaves out a user who never signed in' do
      expect(eligible?(create(:user, last_sign_in_at: nil))).to be false
    end

    it 'leaves out a blocked, deleted or anonymized account' do
      expect(eligible?(create(:user, validation_status: 'blocked', last_sign_in_at: now - 1.day))).to be false
      expect(eligible?(create(:user, deleted: true, last_sign_in_at: now - 1.day))).to be false
      expect(eligible?(create(:user, validation_status: 'anonymized', deleted: true, last_sign_in_at: now - 1.day))).to be false
    end

    it 'leaves out a member of the Entourage team' do
      team_user = create(:user, targeting_profile: 'team', partner: create(:partner, staff: true), last_sign_in_at: now - 1.day)

      expect(eligible?(team_user)).to be false
    end

    it 'includes a user without a targeting profile' do
      expect(eligible?(create(:user, targeting_profile: nil, last_sign_in_at: now - 1.day))).to be true
    end

    it 'never goes beyond 180 days, whatever the variable says' do
      with_env('NEXT_STEPS_NOTIFICATIONS_MAX_INACTIVE_DAYS' => '365') do
        expect(described_class.max_inactive_days).to eq(180)
        expect(eligible?(create(:user, last_sign_in_at: now - 200.days))).to be false
      end
    end
  end

  context 'at launch, limited to 30 days by default' do
    around { |example| with_env('NEXT_STEPS_NOTIFICATIONS_MAX_INACTIVE_DAYS' => nil) { example.run } }

    it 'leaves out a user signed in 40 days ago, and includes one signed in 10 days ago' do
      expect(described_class.max_inactive_days).to eq(30)
      expect(eligible?(create(:user, last_sign_in_at: now - 40.days))).to be false
      expect(eligible?(create(:user, last_sign_in_at: now - 10.days))).to be true
    end
  end

  context 'restricted to some accounts' do
    let!(:listed) { create(:user, last_sign_in_at: now - 1.day) }
    let!(:other) { create(:user, last_sign_in_at: now - 1.day) }

    it 'only includes the listed accounts' do
      with_env('NEXT_STEPS_NOTIFICATIONS_ONLY_USER_IDS' => "#{listed.id}, 0") do
        expect(described_class.users(now: now)).to contain_exactly(listed)
      end
    end

    it 'includes everyone eligible when the variable is not set' do
      with_env('NEXT_STEPS_NOTIFICATIONS_ONLY_USER_IDS' => nil) do
        expect(described_class.users(now: now)).to include(listed, other)
      end
    end
  end

  describe 'no control group' do
    it 'includes every eligible user' do
      users = create_list(:user, 3, last_sign_in_at: now - 1.day)

      expect(described_class.users(now: now)).to include(*users)
    end
  end
end
