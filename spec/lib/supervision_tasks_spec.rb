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

  it 'computes the analyses that are due, then logs what needs an action' do
    entry = Supervision::Snapshot::Entry.new(key: :sms, computed_at: Time.zone.now, ms: 12)
    failed = Supervision::Snapshot::Entry.new(key: :push, failed_at: Time.zone.now, error: 'analyse abandonnée')
    expect(Supervision::Snapshot).to receive(:refresh_due).with(force: false).and_yield(entry, 12).and_yield(failed, 30_001)
    result = Supervision::Overview::Result.new(
      fetched_at: Time.zone.now, sources: [],
      issues: [
        Supervision::Overview::Issue.new(source: 'SMS', state: :error, label: 'SMS', detail: 'x'),
        Supervision::Overview::Issue.new(source: 'Base de données', state: :warning, label: 'Base de données : lignes mortes', detail: 'y')
      ]
    )
    expect(Supervision::Overview).to receive(:call).with(no_args).and_return(result)
    expect(Supervision::SlackAlert).to receive(:call).with(result).and_return(:sent)

    expect { subject }.to output(/source=sms result=ok ms=12.*source=push result=failed ms=30001.*errors=1 warnings=1.*source=sms state=error.*source=base-de-donnees state=warning label=base-de-donnees-lignes-mortes.*type=supervision.alert result=sent/m).to_stdout
  end

  it 'stores the snapshots that the pages read' do
    $redis.flushdb
    allow(Sidekiq::Queue).to receive(:new).with('translation').and_return(double(size: 0, latency: 0))

    expect { subject }.to output(/type=supervision.computed source=database result=ok.*type=supervision.history source=requests values=\d+.*type=supervision.history_purged rows=0/m).to_stdout

    expect(Supervision::Snapshot.keys.map { |key| Supervision::Snapshot.read(key).result }).to all(be_present)
    # the history of every page, the response times included
    expect(SupervisionMeasure.distinct.pluck(:source)).to match_array((Supervision::Snapshot.keys + [:requests]).map(&:to_s))
    expect(SupervisionHourlyMeasure.distinct.pluck(:source)).to match_array %w(push translations salesforce requests database)
  end
end
