require 'rails_helper'

describe SyncSfEntrepriseParticipantJob do
  let(:user) { create(:public_user) }
  let(:sent_fields) { [] }

  before do
    SalesforceServices::Contact.any_instance.stub(:find_id) { contact_id }
    SalesforceServices::Lead.any_instance.stub(:find_id) { lead_id }
    SalesforceServices::SfEntrepriseJoinRequest.any_instance.stub(:upsert_from_fields) { |_join_request, fields| sent_fields << fields }
  end

  subject { described_class.new.perform("campaign-id", user.id) }

  context "with a contact" do
    let(:contact_id) { "contact-id" }
    let(:lead_id) { nil }

    before { subject }

    it { expect(sent_fields.first["ContactId"]).to eq("contact-id") }
    it { expect(sent_fields.first["CampaignId"]).to eq("campaign-id") }
    it { expect(sent_fields.first["Status"]).to eq("Participé") }
  end

  context "without contact, with a lead" do
    let(:contact_id) { nil }
    let(:lead_id) { "lead-id" }

    before { subject }

    it { expect(sent_fields.first["LeadId"]).to eq("lead-id") }
    it { expect(sent_fields.first).not_to have_key("ContactId") }
    it { expect(sent_fields.first["CampaignId"]).to eq("campaign-id") }
  end

  context "when the user is already a member of the campaign" do
    let(:contact_id) { "contact-id" }
    let(:lead_id) { nil }

    before do
      SalesforceServices::SfEntrepriseJoinRequest.any_instance.stub(:upsert_from_fields) do
        raise Restforce::ErrorCode::DuplicateValue.new("DUPLICATE_VALUE: Déjà membre de campagne.")
      end
    end

    it { expect { subject }.not_to raise_error }
  end

  context "when no contact can be found nor created" do
    let(:contact_id) { nil }
    let(:lead_id) { nil }

    before do
      SalesforceServices::Contact.any_instance.stub(:upsert) { nil }
      subject
    end

    it { expect(sent_fields).to be_empty }
  end
end
