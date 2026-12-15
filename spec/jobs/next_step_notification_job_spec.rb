require 'rails_helper'

# Decision 3 (7.1): order of the operations and idempotence of the weekly sends
describe NextStepNotificationJob do
  include ActiveSupport::Testing::TimeHelpers

  let(:monday) { Time.zone.parse('2026-11-30 09:00 Europe/Paris') }
  let(:week_start) { '2026-11-30' }
  let(:user) { create(:public_user, travel_distance: 10, goal: 'offer_help', last_sign_in_at: monday - 10.days) }
  let!(:group) { create(:neighborhood, name: 'Voisins du 1er', latitude: 48.86, longitude: 2.3522) }

  around do |example|
    with_env('NEXT_STEPS_NOTIFICATIONS_ENABLED' => 'true',
             'NEXT_STEPS_NOTIFICATIONS_ONLY_USER_IDS' => nil, 'NEXT_STEPS_EMAIL_SUNSET_AFTER' => nil) do
      travel_to(monday) { example.run }
    end
  end

  before do
    address = create(:address, user: user, latitude: 48.8566, longitude: 2.3522, postal_code: '75001')
    user.update_columns(address_id: address.id, first_sign_in_at: monday - 40.days, created_at: monday - 40.days)
    create(:user_segment, user: user, engagement_segment: 'Contributeur')

    allow(NotificationJob).to receive(:perform_later)
    allow(MemberMailer).to receive(:weekly_planning).and_return(double(deliver_later: true))
    # the planning itself is stubbed: no real event, which the engine would suggest
    allow(OutingTasks).to receive(:upcoming_ids_for_user).and_return([[], [1]])
  end

  def device!
    create(:user_application, user: user, device_family: UserApplication::ANDROID)
  end

  def perform
    described_class.new.perform(user.id, week_start)
  end

  def digests
    ActionMailer::Base.deliveries.select { |mail| mail['X-Mailjet-Campaign']&.value == 'next_step_digest' }
  end

  def channels
    NextStepNotification.where(user: user).order(:channel).pluck(:channel)
  end

  before { ActionMailer::Base.deliveries.clear }

  it 'sends the push and the digest of the hero, and no planning' do
    device!

    perform

    expect(NotificationJob).to have_received(:perform_later).once
    expect(digests.size).to eq(1)
    expect(MemberMailer).not_to have_received(:weekly_planning)
    expect(channels).to eq(%w[email push])
    expect(NextStepNotification.find_by(channel: 'email')).to have_attributes(
      kind: 'neighborhood', target_type: 'Neighborhood', target_id: group.id, week_start: Date.new(2026, 11, 30),
      segment: 'Contributeur', segment_source: 'computed'
    )
    expect(NextStepNotification.pluck(:sent_at)).to all(be_present)
  end

  it 'announces the hero of the card: the app then shows it' do
    perform

    announced = NextStepNotification.find_by(channel: 'email').next_step
    expect(NextSteps::Current.new(user.reload, now: monday + 2.days).call).to eq(announced)
  end

  it 'does not announce the same hero the next Monday: its 7 days are over' do
    perform
    announced = NextStepNotification.find_by(channel: 'email').next_step
    create(:neighborhood, name: 'Voisins du 2e', latitude: 48.861, longitude: 2.3522)

    travel_to(monday + 7.days)
    described_class.new.perform(user.id, '2026-12-07')

    expect(NextStepNotification.find_by(channel: 'email', week_start: Date.new(2026, 12, 7)).next_step).not_to eq(announced)
  end

  it 'sends the planning without choosing a hero when no channel is possible' do
    EmailPreferencesService.update_subscription(user: user, subscribed: false, category: :next_step_digest)

    perform

    expect(NextStep.count).to eq(0)
    expect(MemberMailer).to have_received(:weekly_planning).once
    expect(channels).to eq(%w[planning])
  end

  it 'sends nothing, and chooses no hero, without an address nor a device' do
    user.update_column(:email, nil)

    perform

    expect(NextStep.count).to eq(0)
    expect(MemberMailer).not_to have_received(:weekly_planning)
    expect(channels).to eq([])
  end

  it 'sends the planning without a hero during the welcome journey' do
    user.update_columns(first_sign_in_at: monday - 1.day, created_at: monday - 1.day)

    perform

    expect(NextStep.count).to eq(0)
    expect(MemberMailer).to have_received(:weekly_planning).once
    expect(channels).to eq(%w[planning])
  end

  it 'announces nothing during the welcome journey, even with a hero shown by the app' do
    device!
    user.update_columns(first_sign_in_at: monday - 1.day, created_at: monday - 1.day)
    hero = create(:next_step, user: user, kind: 'neighborhood', target_type: 'Neighborhood', target_id: group.id,
      first_displayed_at: monday - 1.day, expires_at: monday + 6.days)

    perform

    expect(NotificationJob).not_to have_received(:perform_later)
    expect(digests).to be_empty
    expect(MemberMailer).to have_received(:weekly_planning).once
    expect(channels).to eq(%w[planning])
    expect(NextStep.pluck(:id)).to eq([hero.id])
  end

  it 'sends the push and the planning to a user unsubscribed from the digest' do
    device!
    EmailPreferencesService.update_subscription(user: user, subscribed: false, category: :next_step_digest)

    perform

    expect(NotificationJob).to have_received(:perform_later).once
    expect(digests).to be_empty
    expect(MemberMailer).to have_received(:weekly_planning).once
    expect(channels).to eq(%w[planning push])
  end

  it 'sends the planning to a user whose digest is stopped' do
    4.times do |week|
      sent_at = monday - (week + 1).weeks
      create(:next_step_notification, user: user, channel: 'email', week_start: sent_at.to_date, sent_at: sent_at)
    end
    user.update_column(:last_sign_in_at, monday - 20.days)

    perform

    expect(digests).to be_empty
    expect(MemberMailer).to have_received(:weekly_planning).once
  end

  it 'sends nothing twice when run again the same Monday' do
    device!

    2.times { perform }

    expect(NotificationJob).to have_received(:perform_later).once
    expect(digests.size).to eq(1)
    expect(NextStepNotification.count).to eq(2)
  end

  it 'sends no second planning when run again' do
    EmailPreferencesService.update_subscription(user: user, subscribed: false, category: :next_step_digest)

    2.times { perform }

    expect(MemberMailer).to have_received(:weekly_planning).once
  end

  it 'records a failed send, reports it, and takes the row back on retry' do
    allow(MemberMailer).to receive(:next_step_digest).and_raise(Net::ReadTimeout)
    expect(Sentry).to receive(:capture_exception)

    expect { perform }.to raise_error(Net::ReadTimeout)

    failed = NextStepNotification.find_by(channel: 'email')
    expect(failed).to have_attributes(sent_at: nil, error: start_with('Net::ReadTimeout'))
    expect(failed.failed_at).to be_present

    allow(MemberMailer).to receive(:next_step_digest).and_call_original
    perform

    expect(NextStepNotification.where(channel: 'email').count).to eq(1)
    expect(failed.reload).to have_attributes(failed_at: nil, error: nil)
    expect(failed.sent_at).to be_present
  end

  it 'sends nothing to a user who is no longer eligible' do
    device!
    user.update_column(:last_sign_in_at, monday - 200.days)

    perform

    expect(NextStepNotification.count).to eq(0)
    expect(NotificationJob).not_to have_received(:perform_later)
    expect(MemberMailer).not_to have_received(:weekly_planning)
  end
end
