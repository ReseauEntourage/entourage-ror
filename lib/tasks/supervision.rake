namespace :supervision do
  desc 'Compute the supervision analyses that are due (all of them with FORCE=1), log what needs an action, then alert Slack on what changed (every hour, Heroku Scheduler)'
  task refresh_overview: :environment do
    Supervision::Snapshot.refresh_due(force: ENV['FORCE'].present?) do |entry, ms|
      puts "type=supervision.computed source=#{entry.key} result=#{entry.failed? ? 'failed' : 'ok'} ms=#{ms}"
    end

    # the response times are not an analysis of Snapshot: their history is written here; the hours of
    # the history are kept 30 days (neither raises)
    puts "type=supervision.history source=requests values=#{Supervision::History.record_requests.inspect}"
    puts "type=supervision.history_purged rows=#{Supervision::History.purge.inspect}"

    result = Supervision::Overview.call

    puts "type=supervision.refreshed errors=#{result.errors} warnings=#{result.warnings}"
    result.issues.each do |issue|
      puts "type=supervision.issue source=#{issue.source.parameterize} state=#{issue.state} label=#{issue.label.parameterize}"
    end

    # SlackAlert rescues its own errors: a Slack outage must not fail the task
    alert = Supervision::SlackAlert.call(result)
    puts "type=supervision.alert result=#{alert}"
  end
end
