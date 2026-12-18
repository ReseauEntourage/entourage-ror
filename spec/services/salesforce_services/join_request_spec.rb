require 'rails_helper'

describe SalesforceServices::JoinRequest do
  describe "initialize" do
    let(:join_request) { create(:join_request, joinable: joinable) }
    let(:subject) { SalesforceServices::JoinRequest.new(join_request) }

    context "outing" do
      let(:joinable) { create(:outing) }

      it { expect { subject }.not_to raise_error }
    end

    context "neighborhood" do
      let(:joinable) { create(:neighborhood) }

      it { expect { subject }.to raise_error(ArgumentError) }
    end
  end

  describe "is_synchable?" do
    let(:outing) { create(:outing, :outing_class) }
    let(:join_request) { create(:join_request, joinable: outing) }
    let(:subject) { SalesforceServices::JoinRequest.new(join_request).is_synchable? }

    context "outing is synchable" do
      before { SalesforceServices::Outing.any_instance.stub(:is_synchable?) { true } }

      it { expect(subject).to be(true) }
    end

    context "outing is not synchable" do
      before { SalesforceServices::Outing.any_instance.stub(:is_synchable?) { false } }

      it { expect(subject).to be(false) }
    end
  end

  describe "#upsert" do
    let(:join_request) { create(:join_request, joinable: create(:outing)) }
    let(:service) { described_class.new(join_request) }

    before do
      SalesforceServices::Contact.any_instance.stub(:find_id) { contact_id }
      SalesforceServices::Lead.any_instance.stub(:find_id) { lead_id }
      SalesforceServices::Outing.any_instance.stub(:find_id) { "campaign-id" }
      service.stub(:upsert_from_fields) { |fields| fields }
    end

    subject { service.upsert }

    context "with a contact" do
      let(:contact_id) { "existing-contact-id" }
      let(:lead_id) { "lead-id" }

      it { expect(subject["ContactId"]).to eq("existing-contact-id") }
      it { expect(subject).not_to have_key("LeadId") }
      it { expect(subject["CampaignId"]).to eq("campaign-id") }
    end

    context "without contact, with a lead" do
      let(:contact_id) { nil }
      let(:lead_id) { "lead-id" }

      it { expect(subject["LeadId"]).to eq("lead-id") }
      it { expect(subject).not_to have_key("ContactId") }
      it { expect(subject["CampaignId"]).to eq("campaign-id") }

      it "does not create a contact next to the lead" do
        expect_any_instance_of(SalesforceServices::Contact).not_to receive(:upsert)
        subject
      end
    end

    context "without contact nor lead" do
      let(:contact_id) { nil }
      let(:lead_id) { nil }

      before { SalesforceServices::Contact.any_instance.stub(:upsert) { "created-contact-id" } }

      it { expect(subject["ContactId"]).to eq("created-contact-id") }
      it { expect(subject).not_to have_key("LeadId") }
    end

    context "when the contact cannot be created" do
      let(:contact_id) { nil }
      let(:lead_id) { nil }

      before { SalesforceServices::Contact.any_instance.stub(:upsert) { nil } }

      it { expect(subject).to be_nil }
    end
  end

  describe "#upsert campaign" do
    let(:outing) { create(:outing, salesforce_id: linked_salesforce_id) }
    let(:linked_salesforce_id) { nil }
    let(:join_request) { create(:join_request, joinable: outing) }
    let(:service) { described_class.new(join_request) }
    let(:client) { double("client") }

    before do
      SalesforceServices::Contact.any_instance.stub(:find_id) { "contact-id" }
      SalesforceServices::Outing.any_instance.stub(:find_id) { campaign_by_outing_id }
      SalesforceServices::Outing.any_instance.stub(:upsert) { "created-campaign-id" }
      service.stub(:client) { client }
      allow(client).to receive(:query) { linked_campaign ? [linked_campaign] : [] }
      service.stub(:upsert_from_fields) { |fields| fields }
    end

    subject { service.upsert }

    context "found by OutingId__c" do
      let(:campaign_by_outing_id) { "campaign-id" }
      let(:linked_campaign) { nil }

      it { expect(subject["CampaignId"]).to eq("campaign-id") }
    end

    context "outing never synchronized" do
      let(:campaign_by_outing_id) { nil }
      let(:linked_campaign) { nil }

      it { expect(subject["CampaignId"]).to eq("created-campaign-id") }
    end

    context "outing linked to a Campaign without OutingId__c" do
      let(:campaign_by_outing_id) { nil }
      let(:linked_campaign) { { "Id" => "linked-campaign-id", "OutingId__c" => nil } }
      let(:linked_salesforce_id) { "linked-campaign-id" }

      it { expect(subject["CampaignId"]).to eq("linked-campaign-id") }
    end

    context "outing linked to a Campaign the CRM deleted" do
      let(:campaign_by_outing_id) { nil }
      let(:linked_campaign) { nil }
      let(:linked_salesforce_id) { "deleted-campaign-id" }

      it "reports it" do
        expect { subject }.to raise_error(SalesforceServices::CampaignDeleted, /Campaign deleted-campaign-id supprimée.*événement #{outing.id}\./)
      end

      it "does not create it again" do
        expect_any_instance_of(SalesforceServices::Outing).not_to receive(:upsert)
        expect { subject }.to raise_error(SalesforceServices::CampaignDeleted)
      end
    end

    context "outing linked to the Campaign of another outing (copy)" do
      let(:campaign_by_outing_id) { nil }
      let(:linked_campaign) { { "Id" => "original-campaign-id", "OutingId__c" => (outing.id + 1).to_f } }
      let(:linked_salesforce_id) { "original-campaign-id" }

      it { expect(subject["CampaignId"]).to eq("created-campaign-id") }
    end
  end

  describe "#upsert when the person is already a member of the campaign" do
    let(:join_request) { create(:join_request, joinable: create(:outing)) }
    let(:service) { described_class.new(join_request) }
    let(:client) { double("client") }
    let(:existing_member) { { "Id" => "member-id", "Status" => existing_status, "JoinRequestId__c" => existing_join_request_id } }
    let(:existing_status) { "Envoyé" }
    let(:existing_join_request_id) { nil }

    before do
      SalesforceServices::Contact.any_instance.stub(:find_id) { "contact-id" }
      SalesforceServices::Outing.any_instance.stub(:find_id) { "campaign-id" }
      service.stub(:client) { client }
      service.stub(:upsert_from_fields) { raise Restforce::ErrorCode::DuplicateValue.new("DUPLICATE_VALUE: Déjà membre de campagne.") }
      allow(client).to receive(:query) { existing_member ? [existing_member] : [] }
      allow(client).to receive(:update!) { true }
    end

    subject { service.upsert }

    context "invited by the CRM" do
      it { expect(subject).to eq("member-id") }

      it "links the registration and replaces the invitation status" do
        subject
        expect(client).to have_received(:update!).with("CampaignMember", hash_including(Id: "member-id", "JoinRequestId__c" => join_request.id, "Status" => "Inscrit"))
      end

      it "looks for the member of this person in this campaign" do
        subject
        expect(client).to have_received(:query).with(a_string_including("CampaignId = 'campaign-id' and ContactId = 'contact-id'"))
      end
    end

    context "with a status the CRM set afterwards" do
      let(:existing_status) { "Participé" }

      it "links the registration and keeps the status" do
        subject
        expect(client).to have_received(:update!).with("CampaignMember", hash_including("JoinRequestId__c" => join_request.id))
        expect(client).not_to have_received(:update!).with("CampaignMember", hash_including("Status" => anything))
      end
    end

    context "already the member of another registration" do
      let(:existing_join_request_id) { 123.0 }

      it { expect(subject).to eq("member-id") }

      it "changes nothing" do
        subject
        expect(client).not_to have_received(:update!)
      end
    end

    context "when no member is found" do
      let(:existing_member) { nil }

      it { expect { subject }.to raise_error(Restforce::ErrorCode::DuplicateValue) }
    end
  end

  describe "#upsert with a deleted account" do
    let(:join_request) { create(:join_request, joinable: create(:outing)) }
    let(:service) { described_class.new(join_request) }

    before { join_request.user.update_column(:deleted, true) }

    it { expect(service.upsert).to be_nil }

    it "sends nothing to Salesforce" do
      expect(service).not_to receive(:upsert_from_fields)
      expect_any_instance_of(SalesforceServices::Contact).not_to receive(:find_id)
      service.upsert
    end
  end
end
