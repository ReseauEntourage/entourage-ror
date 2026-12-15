require 'rails_helper'

describe SalesforceServices::CampaignMemberPerson do
  describe "#find_or_initialize_fields" do
    let(:user) { create(:public_user) }

    before do
      SalesforceServices::Contact.any_instance.stub(:find_id) { contact_id }
      SalesforceServices::Lead.any_instance.stub(:find_id) { lead_id }
      SalesforceServices::Contact.any_instance.stub(:upsert) { "created-contact-id" }
    end

    subject { described_class.new(user).find_or_initialize_fields }

    context "with a contact" do
      let(:contact_id) { "existing-contact-id" }
      let(:lead_id) { "lead-id" }

      it { expect(subject).to eq({ "ContactId" => "existing-contact-id" }) }
    end

    context "without contact, with a lead" do
      let(:contact_id) { nil }
      let(:lead_id) { "lead-id" }

      it { expect(subject).to eq({ "LeadId" => "lead-id" }) }

      it "does not create a contact next to the lead" do
        expect_any_instance_of(SalesforceServices::Contact).not_to receive(:upsert)
        subject
      end
    end

    context "without contact nor lead" do
      let(:contact_id) { nil }
      let(:lead_id) { nil }

      it { expect(subject).to eq({ "ContactId" => "created-contact-id" }) }
    end

    context "with a deleted account" do
      let(:contact_id) { "existing-contact-id" }
      let(:lead_id) { nil }

      before { user.update_column(:deleted, true) }

      it { expect(subject).to be_nil }

      it "does not look for it in Salesforce" do
        expect_any_instance_of(SalesforceServices::Contact).not_to receive(:find_id)
        subject
      end
    end

    context "when Salesforce refuses the contact as a duplicate" do
      let(:contact_id) { nil }
      let(:lead_id) { nil }
      let(:match_results) { [] }
      let(:error) do
        Restforce::ErrorCode::DuplicatesDetected.new("DUPLICATES_DETECTED: duplicate", {
          status: 400,
          body: [{ "duplicateResult" => { "matchResults" => match_results }, "errorCode" => "DUPLICATES_DETECTED" }]
        })
      end

      before { SalesforceServices::Contact.any_instance.stub(:upsert) { raise error } }

      def match(entity, *ids)
        { "entityType" => entity, "matchRecords" => ids.map { |id| { "record" => { "Id" => id } } } }
      end

      context "matching one lead" do
        let(:match_results) { [match("Lead", "matched-lead-id")] }

        it { expect(subject).to eq({ "LeadId" => "matched-lead-id" }) }
      end

      context "matching one contact" do
        let(:match_results) { [match("Contact", "matched-contact-id")] }

        it { expect(subject).to eq({ "ContactId" => "matched-contact-id" }) }
      end

      context "matching several records" do
        let(:match_results) { [match("Contact", "contact-1"), match("Lead", "lead-1")] }

        it { expect { subject }.to raise_error(Restforce::ErrorCode::DuplicatesDetected) }
      end

      context "without match records" do
        it { expect { subject }.to raise_error(Restforce::ErrorCode::DuplicatesDetected) }
      end
    end

    context "when the contact cannot be created" do
      let(:contact_id) { nil }
      let(:lead_id) { nil }

      before { SalesforceServices::Contact.any_instance.stub(:upsert) { nil } }

      it { expect(subject).to be_nil }
    end
  end
end
