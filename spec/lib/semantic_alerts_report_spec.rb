require 'rails_helper'
require 'rake'

describe 'semantic_matching:alerts_report' do
  before(:all) do
    Rake.application = Rake::Application.new
    Rake.application.rake_require('tasks/semantic_matching', [Rails.root.join('lib').to_s])
    Rake::Task.define_task(:environment)
  end

  after(:all) { Rake.application = Rake::Application.new }

  let(:user) { create(:public_user) }
  let(:action) { create(:solicitation, user: user) }

  def journal status, **attributes
    ContentAlert.create!({ user: user, action_id: action.id, target_id: create(:contribution).id, kind: 'new_content', similarity: 0.7, status: status }.merge(attributes))
  end

  def report
    out = StringIO.new
    $stdout = out
    Rake::Task['semantic_matching:alerts_report'].reenable
    Rake::Task['semantic_matching:alerts_report'].invoke
    out.string
  ensure
    $stdout = STDOUT
  end

  it 'prints the totals by week, kind and status, and the validation rate, without any identifier' do
    journal('sent', sent_at: 1.hour.ago)
    journal('approved')
    journal('rejected')
    journal('proposed')

    out = report

    expect(out).to include('new_content sent=1', 'new_content approved=1', 'new_content rejected=1', 'new_content proposed=1')
    expect(out).to include('validation rate: 66.7 % (2 validated, 1 rejected)')
    expect(out).not_to include(user.id.to_s + ' ')
    expect(out).not_to include(user.phone.to_s)
  end

  it 'says so when no alert was decided' do
    expect(report).to include('validation rate: -')
  end
end
