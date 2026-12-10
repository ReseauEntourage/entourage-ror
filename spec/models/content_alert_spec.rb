require 'rails_helper'

RSpec.describe ContentAlert do
  let(:user) { create(:public_user) }
  let(:action) { create(:solicitation, user: user) }
  let(:target) { create(:contribution) }

  def alert **attributes
    described_class.create!({ user: user, action_id: action.id, target_id: target.id, kind: 'new_content', similarity: 0.7 }.merge(attributes))
  end

  it 'is proposed by default' do
    expect(alert).to have_attributes(status: 'proposed', target_type: 'Entourage')
  end

  it 'proposes a pair once' do
    alert

    expect { alert }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it 'lets a moderator decide an alert once' do
    moderator = create(:pro_user, admin: true)
    one = alert

    expect(one.approve!(by: moderator)).to be(true)
    expect(one).to have_attributes(status: 'approved', reviewed_by_id: moderator.id)
    expect(one.reject!(by: moderator)).to be(false)
    expect(one.reload.status).to eq('approved')
  end

  it 'refuses an unknown status or reason' do
    expect { alert(status: 'banana') }.to raise_error(ActiveRecord::RecordInvalid)
    expect { alert(status: 'skipped', skipped_reason: 'banana') }.to raise_error(ActiveRecord::RecordInvalid)
  end

  it 'counts the days and the weeks in Paris time' do
    night = Time.utc(2026, 12, 6, 23, 30) # Monday 7 December, 0:30, in Paris

    expect(described_class.day_range(night).first).to eq(Time.zone.parse('2026-12-07 00:00 Europe/Paris'))
    expect(described_class.week_range(night).first).to eq(Time.zone.parse('2026-12-07 00:00 Europe/Paris'))
  end
end
