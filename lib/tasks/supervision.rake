namespace :supervision do
  desc 'Recompute the supervision overview and log what needs an action (every 10 minutes, Heroku Scheduler)'
  task refresh_overview: :environment do
    result = Supervision::Overview.call(refresh: true)

    puts "type=supervision.refreshed errors=#{result.errors} warnings=#{result.warnings}"
    result.issues.each do |issue|
      puts "type=supervision.issue source=#{issue.source.parameterize} state=#{issue.state} label=#{issue.label.parameterize}"
    end
  end
end
