require 'rails_helper'
require 'rake'

describe 'supervision:refresh_overview' do
  before(:all) do
    unless Rake::Task.task_defined?('supervision:refresh_overview')
      Rake::Task.define_task(:environment)
      load Rails.root.join('lib/tasks/supervision.rake')
    end
  end

  subject do
    task = Rake::Task['supervision:refresh_overview']
    task.reenable
    task.invoke
  end

  it 'forces the recompute and logs what needs an action' do
    result = Supervision::Overview::Result.new(
      fetched_at: Time.zone.now, sources: [],
      issues: [
        Supervision::Overview::Issue.new(source: 'SMS', state: :error, label: 'SMS', detail: 'x'),
        Supervision::Overview::Issue.new(source: 'Base de données', state: :warning, label: 'Base de données : lignes mortes', detail: 'y')
      ]
    )
    expect(Supervision::Overview).to receive(:call).with(refresh: true).and_return(result)
    expect(Supervision::SlackAlert).to receive(:call).with(result).and_return(:sent)

    expect { subject }.to output(/errors=1 warnings=1.*source=sms state=error.*source=base-de-donnees state=warning label=base-de-donnees-lignes-mortes.*type=supervision.alert result=sent/m).to_stdout
  end
end
