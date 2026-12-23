require 'rails_helper'

describe SalesforceServices::ContactTableInterface do
  let(:user) { create :user, birthdate: "1879-03-14", options: {
    gender: "female",
    discovery_source: "social",
  } }

  describe '#mapped_fields' do
    subject { described_class.new(instance: user).mapped_fields }

    it { expect(subject).to have_key("Genre__c") }
    it { expect(subject["Genre__c"]).to eq("Femme") }

    it { expect(subject).to have_key("Date_de_naissance__c") }
    it { expect(subject["Date_de_naissance__c"]).to eq("1879-03-14") }

    it { expect(subject).to have_key("Comment_nous_avez_vous_connu__c") }
    it { expect(subject["Comment_nous_avez_vous_connu__c"]).to eq("Autres réseaux (facebook, twitter, instagram...)") }

    context "with an empty birthdate" do
      before { user.update_column(:birthdate, "") }

      it { expect(subject["Birthdate"]).to be_nil }
      it { expect(subject["Date_de_naissance__c"]).to be_nil }
    end

    it { expect(subject["Casquettes_r_les__c"]).to eq("ENT User de l'app") }
    it { expect(subject["Reseaux__c"]).to eq("Entourage") }
  end

  describe '.merge_casquettes' do
    subject { described_class.merge_casquettes(current, local) }

    let(:local) { "ENT User de l'app" }

    context 'keeps a regular donor casquette' do
      let(:current) { "Donateur régulier;ENT User de l'app" }

      it { expect(subject).to eq("Donateur régulier;ENT User de l'app") }
    end

    context 'keeps a one-off donor casquette' do
      let(:current) { 'Donateur ponctuel' }

      it { expect(subject).to eq("Donateur ponctuel;ENT User de l'app") }
    end

    context 'keeps an Entourage Pro casquette' do
      let(:current) { "PRO Coach Coup de pouce;ENT User de l'app" }

      it { expect(subject).to eq("PRO Coach Coup de pouce;ENT User de l'app") }
    end

    context 'swaps the LOCAL casquette when the user becomes an ambassador' do
      let(:current) { "Donateur régulier;ENT User de l'app" }
      let(:local) { 'ENT Ambassadeur' }

      it { expect(subject).to eq('Donateur régulier;ENT Ambassadeur') }
    end

    context 'does not duplicate the LOCAL casquette' do
      let(:current) { "ENT User de l'app;ENT User de l'app" }

      it { expect(subject).to eq("ENT User de l'app") }
    end

    context 'never adds a donor casquette' do
      let(:current) { nil }

      it { expect(subject).to eq("ENT User de l'app") }
    end

    context 'with an empty value' do
      let(:current) { '' }

      it { expect(subject).to eq("ENT User de l'app") }
    end
  end

  describe '.merge_reseaux' do
    subject { described_class.merge_reseaux(current) }

    context 'keeps LinkedOut' do
      let(:current) { 'LinkedOut' }

      it { expect(subject).to eq('LinkedOut;Entourage') }
    end

    context 'does not duplicate Entourage' do
      let(:current) { 'Entourage' }

      it { expect(subject).to eq('Entourage') }
    end

    context 'with no value' do
      let(:current) { nil }

      it { expect(subject).to eq('Entourage') }
    end
  end
end
