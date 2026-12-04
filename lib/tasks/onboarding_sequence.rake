namespace :onboarding_sequence do
  desc 'send_emails'
  task send_emails: :environment do
    def at_day n, options={}, &block
      DailyTaskHelper.at_day n, options, &block
    end

    target_hour = [8, 30]

    current_run_at = Time.zone.now
    redis_key = 'onboarding_sequence:last_run'
    redis_date = current_run_at.strftime('%Y-%m-%d')
    last_run_at = $redis.get(redis_key)

    if last_run_at
      last_run_at = Time.zone.parse(last_run_at)
      # never run twice on the same date
      next unless current_run_at.midnight > last_run_at.midnight
    end

    # only run at or after target hour
    next unless ([current_run_at.hour, current_run_at.min] <=> target_hour) >= 0

    # at_day 8, after: :registration do |user|
    #   MemberMailer.onboarding_day_8(user).deliver_later
    # end

    welcome_video = Resource.find_by(tag: :welcome)

    at_day 5, after: :registration do |user|
      next unless welcome_video.present?
      next unless user.is_offer_help? || user.is_ask_for_help?
      next if user.has_watched_resource?(welcome_video.id)
      # step skipped by the member, or journey removed from the home
      next unless Onboarding::Journey.new(user).reminders_allowed?('welcome_watched')

      MemberMailer.unseen_video_day_5(user).deliver_later
    end

    at_day 15, after: :action_creation do |action|
      MemberMailer.action_follow_up_day_15(action).deliver_later
    end

    $redis.set(redis_key, redis_date)
  end

  desc 'send_incomplete_profile_email'
  task send_incomplete_profile_email: :environment do
    Onboarding::EmailerService.deliver_incomplete_profile_email
  end

  desc 'send_papotages_invitation_email'
  task send_papotages_invitation_email: :environment do
    Onboarding::EmailerService.deliver_papotages_invitation_email
  end

  desc 'send_welcome_messages'
  task send_welcome_messages: :environment do
    Onboarding::ChatMessagesService.deliver_welcome_message
  end

  desc 'papotages_invitation'
  task papotages_invitation: :environment do
    Onboarding::EmailerService.deliver_papotages_invitation_j7_email
  end

  desc 'One-off: resend the invitations blocked by a Mailjet template error. ' \
       'CAMPAIGN=papotages_invitation_j7|first_steps_invitation SINCE=<time> BEFORE=<time> [APPLY=1] (dry run without APPLY)'
  task resend_blocked_invitations: :environment do
    report = Onboarding::BlockedInvitationsResender.new(
      campaign: ENV.fetch('CAMPAIGN'),
      since: Time.zone.parse(ENV.fetch('SINCE')),
      before: Time.zone.parse(ENV.fetch('BEFORE')),
      dry_run: ENV['APPLY'] != '1'
    ).call

    puts "type=blocked_invitations_resender.#{ENV['APPLY'] == '1' ? 'applied' : 'dry_run'} campaign=#{ENV['CAMPAIGN']} " \
         "candidates=#{report.candidates} resendable=#{report.resendable} resent=#{report.resent} " \
         "not_sent=#{report.not_sent} errors=#{report.errors} skipped=#{report.skipped.to_h}"
  end

  desc 'Persist the removal of the expired welcome journeys (daily, Heroku Scheduler)'
  task remove_expired_journeys: :environment do
    RemoveExpiredOnboardingJourneysJob.perform_now
  end
end
