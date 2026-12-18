require 'rails_helper'

describe SalesforceJob do
  let!(:user) { create(:public_user) } # before the stub: its creation is synchronized too
  let(:salesforce) { instance_double(Salesforcable::SalesforceStruct) }

  before do
    SalesforceJob.any_instance.unstub(:perform) # stubbed for the whole suite (rails_helper)
    allow_any_instance_of(User).to receive(:sf).and_return(salesforce)
  end

  it 'forgets a past failure once the record is synchronized' do
    SalesforceSyncFailure.record!('User', user.id, 'upsert', StandardError.new('boom'))
    allow(salesforce).to receive(:upsert)

    described_class.new.perform('User', user.id, 'upsert')

    expect(SalesforceSyncFailure.count).to eq 0
  end

  it 'records the failure, with its cause, and still raises it (the job does not retry)' do
    allow(salesforce).to receive(:upsert).and_raise(Restforce::ResponseError.new('INVALID_FIELD: no such column'))

    expect { described_class.new.perform('User', user.id, 'upsert') }.to raise_error(Restforce::ResponseError)

    expect(SalesforceSyncFailure.last).to have_attributes(
      record_type: 'User', record_id: user.id, verb: 'upsert', error_class: 'Restforce::ResponseError', failures_count: 1
    )
  end

  context 'when nothing is sent on purpose (Campaign deleted in Salesforce)' do
    before do
      allow(salesforce).to receive(:upsert).and_raise(
        SalesforceServices::CampaignDeleted.new(campaign_id: '701AB00000Xyz12AAA', outing_id: 123)
      )
    end

    it 'does not fail' do
      expect { described_class.new.perform('User', user.id, 'upsert') }.not_to raise_error
    end

    it 'records it for the supervision page, one cause for every outing' do
      described_class.new.perform('User', user.id, 'upsert')

      expect(SalesforceSyncFailure.last).to have_attributes(
        record_type: 'User', record_id: user.id, verb: 'upsert', error_class: 'SalesforceServices::CampaignDeleted'
      )
      expect(SalesforceSyncFailure.last.reason).to eq(
        "Campaign … supprimée dans Salesforce : l'inscription n'est pas envoyée. Pour la recréer, vider le salesforce_id de l'événement #."
      )
    end
  end

  it 'counts the failures of the same record' do
    allow(salesforce).to receive(:update).and_raise(StandardError, 'boom')

    2.times { expect { described_class.new.perform('User', user.id, 'update') }.to raise_error(StandardError) }

    expect(SalesforceSyncFailure.pluck(:failures_count)).to eq [2]
  end

  it 'does not report a record that no longer exists' do
    expect { described_class.new.perform('User', 0, 'update') }.to raise_error(ActiveRecord::RecordNotFound)

    expect(SalesforceSyncFailure.count).to eq 0
  end

  it 'synchronizes as before' do
    expect(salesforce).to receive(:destroy)

    described_class.new.perform('User', user.id, 'destroy')
  end
end
