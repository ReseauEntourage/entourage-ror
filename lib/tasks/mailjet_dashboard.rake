namespace :mailjet do
  desc 'Recompute the super admin emails dashboard (daily, Heroku Scheduler)'
  task refresh_dashboard: :environment do
    result = MailjetDashboardService.call(refresh: true)
    failing = result.rows.reject { |row| row.state == :ok }

    puts "type=mailjet_dashboard.refreshed campaigns=#{result.rows.size} failing=#{failing.size} unregistered=#{result.rows.count(&:unregistered)}"
    failing.each { |row| puts "type=mailjet_dashboard.failing campaign=#{row.name} state=#{row.state} last_run_failed=#{row.last_run_failed}/#{row.last_run_total} last_sent_at=#{row.last_sent_at&.iso8601}" }
  end
end
