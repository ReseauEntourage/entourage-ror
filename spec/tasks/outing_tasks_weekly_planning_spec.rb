require 'rails_helper'
require 'tasks/outing_tasks'

# 5.4: the weekly digest replaces the planning for the users it serves
describe OutingTasks, '.send_email_with_upcoming' do
  let!(:recent) { create(:public_user, last_sign_in_at: 10.days.ago) }
  let!(:beyond_tier) { create(:public_user, last_sign_in_at: 40.days.ago) }
  let!(:team) { create(:public_user, targeting_profile: 'team', partner: create(:partner, staff: true), last_sign_in_at: 10.days.ago) }

  def planning_recipients
    recipients = []
    allow(described_class).to receive(:send_email_with_upcoming_to_user) { |user_id| recipients << user_id }

    described_class.send_email_with_upcoming

    recipients
  end

  around do |example|
    with_env('NEXT_STEPS_NOTIFICATIONS_MAX_INACTIVE_DAYS' => nil, 'NEXT_STEPS_NOTIFICATIONS_ONLY_USER_IDS' => nil) { example.run }
  end

  it 'does not change while the digest is off' do
    with_env('NEXT_STEPS_NOTIFICATIONS_ENABLED' => nil) do
      expect(planning_recipients).to include(recent.id, beyond_tier.id, team.id)
    end
  end

  it 'leaves the users of the digest out once it is on, and serves the others as before' do
    with_env('NEXT_STEPS_NOTIFICATIONS_ENABLED' => 'true') do
      recipients = planning_recipients

      expect(recipients).not_to include(recent.id)
      expect(recipients).to include(beyond_tier.id, team.id)
    end
  end

  it 'serves the users left out of the test accounts as before' do
    with_env('NEXT_STEPS_NOTIFICATIONS_ENABLED' => 'true', 'NEXT_STEPS_NOTIFICATIONS_ONLY_USER_IDS' => recent.id.to_s) do
      other = create(:public_user, last_sign_in_at: 5.days.ago)

      recipients = planning_recipients

      expect(recipients).not_to include(recent.id)
      expect(recipients).to include(other.id)
    end
  end
end
