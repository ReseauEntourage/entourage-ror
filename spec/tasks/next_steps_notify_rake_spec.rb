require 'rails_helper'
require 'rake'

# Decision 1 (7.2, 7.3): a daily task at 08:00 UTC, active on Monday between 9:00
# and 10:59, Paris time (9 in winter, 10 in summer)
describe 'next_steps:notify' do
  include ActiveSupport::Testing::TimeHelpers

  before(:all) do
    Rake.application.rake_require('tasks/next_steps', [Rails.root.join('lib').to_s])
    Rake::Task.define_task(:environment)
  end

  let(:task) { Rake::Task['next_steps:notify'] }
  let(:paris) { Time.find_zone('Europe/Paris') }
  let(:winter_monday) { paris.parse('2026-11-30 09:00') }
  let(:summer_monday) { paris.parse('2026-06-01 09:00') }
  let!(:user) { create(:public_user, last_sign_in_at: winter_monday - 10.days) }
  let(:enqueued) { [] }

  around do |example|
    with_env('NEXT_STEPS_NOTIFICATIONS_ENABLED' => 'true',
             'NEXT_STEPS_NOTIFICATIONS_ONLY_USER_IDS' => nil, 'DRY_RUN' => nil) { example.run }
  end

  before do
    task.reenable
    allow(NextStepNotificationJob).to receive(:perform_async) { |user_id, week_start| enqueued << [user_id, week_start] }
  end

  def run_at time
    travel_to(time) { expect { task.invoke }.to output.to_stdout }
    task.reenable
  end

  it 'enqueues nothing while the flag is off' do
    with_env('NEXT_STEPS_NOTIFICATIONS_ENABLED' => nil) { run_at(winter_monday) }

    expect(enqueued).to be_empty
  end

  it 'enqueues nothing on another day, nor on Monday before 9 or from 11' do
    run_at(winter_monday + 1.day)
    run_at(winter_monday - 1.minute)
    run_at(winter_monday + 2.hours)

    expect(enqueued).to be_empty
  end

  it 'enqueues the eligible users on Monday from 9:00 to 10:59, Paris time, in winter' do
    run_at(winter_monday)
    run_at(winter_monday + 119.minutes)

    expect(enqueued).to eq([[user.id, '2026-11-30'], [user.id, '2026-11-30']])
  end

  it 'enqueues them from 9:00 to 10:59 Paris time in summer too' do
    user.update_column(:last_sign_in_at, summer_monday - 10.days)

    run_at(summer_monday - 1.minute)
    run_at(summer_monday + 2.hours)
    expect(enqueued).to be_empty

    run_at(summer_monday)
    expect(enqueued).to eq([[user.id, '2026-06-01']])
  end

  it 'enqueues at the daily 08:00 UTC run: 9 Paris time in winter, 10 in summer' do
    run_at(Time.utc(2026, 11, 30, 8))
    expect(enqueued).to eq([[user.id, '2026-11-30']])

    enqueued.clear
    user.update_column(:last_sign_in_at, summer_monday - 10.days)

    run_at(Time.utc(2026, 6, 1, 8))
    expect(enqueued).to eq([[user.id, '2026-06-01']])
  end

  it 'may enqueue a user again when run twice the same Monday, but sends nothing twice' do
    run_at(winter_monday)
    run_at(winter_monday + 10.minutes)

    # no lock: the user has no row yet at the second run. The job is idempotent
    # (unique row per user, channel and week), see next_step_notification_job_spec
    expect(enqueued).to eq([[user.id, '2026-11-30'], [user.id, '2026-11-30']])
  end

  it 'enqueues a Dormant user of 170 days from the first Monday' do
    dormant = create(:public_user, last_sign_in_at: winter_monday - 170.days)

    run_at(winter_monday)

    expect(enqueued).to include([dormant.id, '2026-11-30'])
  end

  it 'leaves out the users who already have a row this week, and the users who are not eligible' do
    other = create(:public_user, last_sign_in_at: winter_monday - 10.days)
    create(:next_step_notification, user: other, channel: 'push', week_start: Date.new(2026, 11, 30))
    create(:public_user, last_sign_in_at: winter_monday - 200.days)

    run_at(winter_monday)

    expect(enqueued).to eq([[user.id, '2026-11-30']])
  end

  describe 'DRY_RUN' do
    it 'enqueues nothing, runs no engine, and prints aggregates only, whatever the hour and the flag' do
      create(:user_application, user: user, device_family: UserApplication::ANDROID)
      expect(NextSteps::Current).not_to receive(:new)

      output = with_env('DRY_RUN' => 'true', 'NEXT_STEPS_NOTIFICATIONS_ENABLED' => nil) do
        travel_to(winter_monday + 1.day) do
          capture = StringIO.new
          $stdout = capture
          task.invoke
          capture.string
        ensure
          $stdout = STDOUT
        end
      end

      expect(enqueued).to be_empty
      expect(NextStep.count).to eq(0)
      expect(output).to include('DRY_RUN eligible=1 with_email=1 with_device=1 unsubscribed_from_digest=0 digest_stopped=0')
      expect(output).not_to include(user.id.to_s + ' ')
      expect(output).not_to include(user.email)
    end
  end
end
