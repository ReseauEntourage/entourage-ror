require 'tasks/salesforce_tasks'

namespace :salesforce do
  # dry run by default; options: SINCE=2026-04-29 AFTER_ID=<user_id> LIMIT=<n> DRY_RUN=false
  desc 'Resync users with Salesforce (users updated since the Compte_App__c sync bug)'
  task resync_users: :environment do
    since = ENV['SINCE'].present? ? Date.parse(ENV['SINCE']) : SalesforceTasks::USERS_SYNC_BROKEN_SINCE
    dry_run = ENV['DRY_RUN'] != 'false'

    if api_requests = SalesforceTasks.daily_api_requests
      puts "Salesforce daily API requests: #{api_requests['Remaining']} remaining / #{api_requests['Max']}"
    end

    user_ids = SalesforceTasks.resync_users(
      since: since,
      after_id: ENV['AFTER_ID'].presence&.to_i,
      limit: ENV['LIMIT'].presence&.to_i,
      dry_run: dry_run
    )

    puts "#{user_ids.size} users #{dry_run ? 'to resync (dry run)' : 'enqueued'} since #{since}, ~#{user_ids.size * SalesforceTasks::API_CALLS_PER_USER} API calls"
    puts "last user id: #{user_ids.last} (use AFTER_ID=#{user_ids.last} for the next batch)" if user_ids.any?
  end

  # dry run by default; options: SINCE=2026-01-01 ONLY=outings,users,join_requests,entreprise,failures
  # LIMIT=<n per step> MIN_API_REQUESTS=20000 PAUSE=<seconds> DRY_RUN=false
  desc 'Synchronize one by one, without Sidekiq, what was never synchronized with Salesforce since SINCE'
  task catch_up: :environment do
    since = ENV['SINCE'].present? ? Date.parse(ENV['SINCE']) : SalesforceTasks::CATCH_UP_SINCE
    steps = ENV['ONLY'].present? ? ENV['ONLY'].split(',').map(&:strip) : SalesforceTasks::CATCH_UP_STEPS
    dry_run = ENV['DRY_RUN'] != 'false'
    min_api_requests = (ENV['MIN_API_REQUESTS'].presence || SalesforceTasks::CATCH_UP_MIN_API_REQUESTS).to_i

    unknown = steps - SalesforceTasks::CATCH_UP_STEPS
    abort "unknown steps: #{unknown.join(', ')} (steps: #{SalesforceTasks::CATCH_UP_STEPS.join(', ')})" if unknown.any?

    if api_requests = SalesforceTasks.daily_api_requests
      puts "Salesforce daily API requests: #{api_requests['Remaining']} remaining / #{api_requests['Max']}, stops below #{min_api_requests}"
    end
    puts "#{dry_run ? '[dry run] ' : ''}catch-up since #{since}: #{steps.join(', ')}"

    report = SalesforceTasks.catch_up(
      since: since,
      steps: steps,
      limit: ENV['LIMIT'].presence&.to_i,
      dry_run: dry_run,
      min_api_requests: min_api_requests,
      pause: ENV['PAUSE'].to_f
    )

    report.each { |step, result| puts "#{step}: #{result.inspect}" }
    puts 'stopped before the end: fewer API requests left than MIN_API_REQUESTS, run it again tomorrow' if report.values.any? { |result| result[:stopped] }

    if api_requests = SalesforceTasks.daily_api_requests
      puts "Salesforce daily API requests: #{api_requests['Remaining']} remaining / #{api_requests['Max']}"
    end
  end

  # dry run by default; options: SINCE=2026-05-03 (default: 6 months ago) DRY_RUN=false
  desc 'EN-8689 backfill Campaign.MeetingLink__c with the event_url of online outings (no save, no callback)'
  task backfill_meeting_links: :environment do
    since = ENV['SINCE'].present? ? Date.parse(ENV['SINCE']) : 6.months.ago.to_date
    dry_run = ENV['DRY_RUN'] != 'false'
    prefix = dry_run ? '[dry run] ' : ''

    if api_requests = SalesforceTasks.daily_api_requests
      puts "Salesforce daily API requests: #{api_requests['Remaining']} remaining / #{api_requests['Max']}"
    end

    report = SalesforceTasks.backfill_meeting_links(since: since, dry_run: dry_run)

    puts "online outings since #{since}, by status: #{report[:statuses]}"
    report[:updated].each do |outing_id, from, to|
      puts "#{prefix}outing #{outing_id}: #{from.inspect} => #{to}"
    end
    [:not_found, :too_long, :errors].each do |key|
      puts "#{key}: #{report[key].inspect}" if report[key].any?
    end
    puts prefix + [:updated, :up_to_date, :not_found, :too_long, :errors].map { |key| "#{key}=#{report[key].size}" }.join(' ')
  end
end
