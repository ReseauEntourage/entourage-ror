namespace :next_steps do
  desc 'Warn Sentry when no papotage is scheduled within 7 days, or when the engagement segments are more than 2 days old (Heroku Scheduler, daily)'
  task alert: :environment do
    NextSteps::Alert.call
  end

  desc 'Delete the next steps and the interactions older than 6 months (Heroku Scheduler, daily)'
  task purge: :environment do
    deleted = NextSteps::Purge.expired

    puts "next_steps:purge #{deleted.map { |table, count| "#{table}=#{count}" }.join(' ')}"
  end

  desc 'Enqueue the weekly push and digest of the suggestions, on Monday at 9, Paris time (Heroku Scheduler, hourly). DRY_RUN=true: aggregates only, nothing enqueued'
  task notify: :environment do
    if ENV['DRY_RUN'].to_s.downcase == 'true'
      counts = NextSteps::Notifications::Weekly.dry_run

      puts "next_steps:notify DRY_RUN #{counts.map { |key, value| value.is_a?(Hash) ? value.map { |tier, count| "#{key}.#{tier}=#{count}" } : "#{key}=#{value}" }.flatten.join(' ')}"
    else
      enqueued = NextSteps::Notifications::Weekly.call

      puts "next_steps:notify enqueued=#{enqueued}"
    end
  end
end
