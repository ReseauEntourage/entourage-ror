require 'rails_helper'

# « Arrêt de l'email sans réaction » (5.2)
RSpec.describe NextSteps::Notifications::EmailSunset do
  let(:user) { create(:user, last_sign_in_at: Time.zone.parse('2026-10-01 10:00')) }
  let(:mondays) { (0..3).map { |week| Time.zone.parse('2026-11-09 09:00') + week.weeks } }

  around { |example| with_env('NEXT_STEPS_EMAIL_SUNSET_AFTER' => nil) { example.run } }

  def digests! opened: []
    mondays.each_with_index do |monday, index|
      create(:next_step_notification, user: user, channel: 'email', week_start: monday.to_date, sent_at: monday,
                                      opened_at: opened.include?(index) ? monday + 1.hour : nil)
    end
  end

  it 'stops the digest after 4 digests without an opening, without a sign-in since' do
    digests!

    expect(described_class.stopped?(user)).to be true
  end

  it 'keeps sending when one of the last 4 digests was opened' do
    digests!(opened: [1])

    expect(described_class.stopped?(user)).to be false
  end

  it 'sends the next digest after 3 digests without an opening (fewer than 4 sent)' do
    mondays.first(3).each { |monday| create(:next_step_notification, user: user, week_start: monday.to_date, sent_at: monday) }

    expect(described_class.stopped?(user)).to be false
  end

  it 'starts again after a sign-in' do
    digests!
    user.update_column(:last_sign_in_at, mondays.last + 2.days)

    expect(described_class.stopped?(user)).to be false
  end

  it 'only counts the digests sent, not those that failed' do
    digests!
    NextStepNotification.order(:sent_at).first.update_columns(sent_at: nil, failed_at: mondays.first)

    expect(described_class.stopped?(user)).to be false
  end

  it 'is off when NEXT_STEPS_EMAIL_SUNSET_AFTER is 0' do
    digests!

    with_env('NEXT_STEPS_EMAIL_SUNSET_AFTER' => '0') do
      expect(described_class.stopped?(user)).to be false
    end
  end

  it 'never looks at the push' do
    mondays.each { |monday| create(:next_step_notification, user: user, channel: 'push', week_start: monday.to_date, sent_at: monday) }

    expect(described_class.stopped?(user)).to be false
  end
end
