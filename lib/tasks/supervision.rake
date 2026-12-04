namespace :supervision do
  desc 'Recompute the supervision overview and log what needs an action, then alert Slack on what changed (every hour, Heroku Scheduler)'
  task refresh_overview: :environment do
    result = Supervision::Overview.call(refresh: true)

    puts "type=supervision.refreshed errors=#{result.errors} warnings=#{result.warnings}"
    result.issues.each do |issue|
      puts "type=supervision.issue source=#{issue.source.parameterize} state=#{issue.state} label=#{issue.label.parameterize}"
    end

    # SlackAlert rescues its own errors: a Slack outage must not fail the task
    alert = Supervision::SlackAlert.call(result)
    puts "type=supervision.alert result=#{alert}"
  end
end
