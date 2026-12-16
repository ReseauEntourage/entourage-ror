require 'rails_helper'

describe SalesforceServices::PersonLookup do
  describe ".phone_variants" do
    it { expect(described_class.phone_variants("+33612345678")).to eq(["+33612345678", "0612345678", "06 12 34 56 78", "+33 6 12 34 56 78"]) }
    it { expect(described_class.phone_variants("+32470123456")).to eq(["+32470123456"]) }
  end

  describe ".where_clause" do
    let(:user) { build(:public_user, phone: "+33612345678", email: "Some.One@Example.com") }
    let(:fields) { [{ name: "Phone" }, { name: "MobilePhone" }, { name: "HomePhone" }, { name: "Email" }] }

    before { SalesforceServices::TableInterface.stub(:fields) { fields } }

    subject { described_class.where_clause("Contact", user) }

    it "searches the personal phone fields the table has, in every format" do
      expect(subject).to include("Phone IN ('+33612345678', '0612345678', '06 12 34 56 78', '+33 6 12 34 56 78')")
      expect(subject).to include("MobilePhone IN (")
    end

    it { expect(subject).not_to include("HomePhone") }
    it { expect(subject).not_to include("FormattedPhone__c") }
    it { expect(subject).to include("Email = 'some.one@example.com'") }

    context "without email" do
      let(:user) { build(:public_user, phone: "+33612345678", email: nil) }

      it { expect(subject).not_to include("Email") }
    end

    context "when the table description cannot be read" do
      let(:fields) { [] }

      it { expect(subject).to start_with("Phone IN (") }
      it { expect(subject).to include("FormattedPhone__c IN (") }
      it { expect(subject).not_to include("MobilePhone") }
    end

    context "with a quote in the email" do
      let(:user) { build(:public_user, phone: "+33612345678", email: "o'neil@example.com") }

      it { expect(subject).to include("Email = 'o\\'neil@example.com'") }
    end
  end
end
