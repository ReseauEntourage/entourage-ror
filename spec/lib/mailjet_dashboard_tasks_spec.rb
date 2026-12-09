require 'rails_helper'
require 'rake'

describe 'mailjet:refresh_dashboard' do
  before(:all) do
    unless Rake::Task.task_defined?('mailjet:refresh_dashboard')
      Rake::Task.define_task(:environment)
      load Rails.root.join('lib/tasks/mailjet_dashboard.rake')
    end
  end

  let(:failing) { MailjetDashboardService::Row.new(name: 'welcome', last_run_total: 2, last_run_failed: 2, total: 2, failed: 2, delivered: 0, pending: 0) }
  let(:healthy) { MailjetDashboardService::Row.new(name: 'badge', last_run_total: 2, last_run_failed: 0, total: 2, failed: 0, delivered: 2, pending: 0) }

  subject do
    task = Rake::Task['mailjet:refresh_dashboard']
    task.reenable
    task.invoke
  end

  it 'forces the recompute of the dashboard and lists the failing campaigns' do
    result = MailjetDashboardService::Result.new(rows: [failing, healthy], fetched_at: Time.zone.now)
    expect(MailjetDashboardService).to receive(:call).with(refresh: true).and_return(result)

    expect { subject }.to output(/campaigns=2 failing=1.*campaign=welcome state=error/m).to_stdout
  end

  it 'lists a silent campaign too, with its last send, and counts the campaigns outside the registry' do
    silent = MailjetDashboardService::Row.new(name: 'first_steps_papotages_invitation', last_run_total: 0, last_run_failed: 0, total: 0, failed: 0, delivered: 0, pending: 0, silent: true, silence_after: 14.days.to_i)
    unknown = MailjetDashboardService::Row.new(name: 'mystery', last_run_total: 1, last_run_failed: 0, total: 1, failed: 0, delivered: 1, pending: 0, unregistered: true)
    result = MailjetDashboardService::Result.new(rows: [silent, healthy, unknown], fetched_at: Time.zone.now)
    allow(MailjetDashboardService).to receive(:call).with(refresh: true).and_return(result)

    expect { subject }.to output(/campaigns=3 failing=1 unregistered=1.*campaign=first_steps_papotages_invitation state=silent/m).to_stdout
  end

  it 'fails when Mailjet can not be read, so that the Scheduler run is reported as failed' do
    allow(MailjetDashboardService).to receive(:call).and_raise(MailjetDashboardService::Error, 'Mailjet 401')

    expect { subject }.to raise_error(MailjetDashboardService::Error)
  end
end
