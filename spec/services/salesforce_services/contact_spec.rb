require 'rails_helper'

describe SalesforceServices::Contact do
  describe '#update' do
    let(:user) { create :user }
    let(:service) { described_class.new(user) }
    let(:client) { double('salesforce client') }
    let(:current) { { 'Casquettes_r_les__c' => 'Donateur régulier;PRO Coach Coup de pouce', 'Reseaux__c' => 'LinkedOut' } }

    before do
      service.stub(:client) { client }
      service.stub(:find_id) { contact_id }
      client.stub(:query) { [current] }
      client.stub(:update) { true }
    end

    subject { service.update }

    context 'with an existing contact' do
      let(:contact_id) { 'contact-id' }

      it 'keeps the casquettes and networks set by other systems' do
        subject

        expect(client).to have_received(:update).with('Contact', hash_including(
          Id: 'contact-id',
          'Casquettes_r_les__c' => "Donateur régulier;PRO Coach Coup de pouce;ENT User de l'app",
          'Reseaux__c' => 'LinkedOut;Entourage'
        ))
      end

      context 'when the user is an ambassador' do
        let(:current) { { 'Casquettes_r_les__c' => "Donateur ponctuel;ENT User de l'app", 'Reseaux__c' => 'Entourage' } }

        before { user.stub(:ambassador?) { true } }

        it 'swaps the LOCAL casquette only' do
          subject

          expect(client).to have_received(:update).with('Contact', hash_including(
            'Casquettes_r_les__c' => 'Donateur ponctuel;ENT Ambassadeur',
            'Reseaux__c' => 'Entourage'
          ))
        end
      end
    end

    context 'without an existing contact' do
      let(:contact_id) { nil }

      it 'does not call Salesforce' do
        subject

        expect(client).not_to have_received(:query)
        expect(client).not_to have_received(:update)
      end
    end
  end
end
