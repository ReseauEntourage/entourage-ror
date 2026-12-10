require 'rails_helper'

# The types of a need answered by meaning (SEMANTIC_NEED_TYPES): lieux, events, groups, contents, and the
# requests shown to the author of an offer. The test model compares words (spec/support/embedding_backend.rb).
RSpec.describe NextSteps::Providers, 'by meaning' do
  let(:user) { create(:public_user, travel_distance: 10) }
  let(:paris) { { latitude: 48.8566, longitude: 2.3522 } }
  let(:need) { NextSteps::Need.for(user) }
  let(:types) { 'poi,outing,neighborhood,content,request' }

  def locate! user
    address = create(:address, user: user, postal_code: '75001', **paris)
    user.update_column(:address_id, address.id)
    user.reload
  end

  def providers
    described_class.new(user, NextSteps::Exclusions.new(user, placement: :hero), need: need)
  end

  def targets type
    providers.candidates(type).map(&:target)
  end

  def embed! *records
    EmbeddingServices::Store.new.vectors_for([solicitation] + records)
  end

  let!(:solicitation) { create(:solicitation, user: user, title: 'Imprimer mon curriculum', description: '', section_list: ['services'], **paris) }

  around do |example|
    with_env('SEMANTIC_MATCHING_ENABLED' => 'true', 'SEMANTIC_NEED_TYPES' => types) { example.run }
  end

  before { locate!(user) }

  describe 'lieux solidaires' do
    before { create(:category, id: 43, name: 'Laver son linge') }

    let!(:printer) { create(:poi, name: 'Imprimer curriculum gratuit', latitude: 48.86, longitude: 2.3522) }
    let!(:laundry) { create(:poi, name: 'Laverie solidaire', category_id: 43, latitude: 48.86, longitude: 2.3522) }
    let!(:far_printer) { create(:poi, name: 'Imprimer curriculum gratuit', latitude: 48.93, longitude: 2.3522) } # ~8 km
    let!(:unlisted_printer) { create(:poi, name: 'Imprimer curriculum bureau', validated: false, latitude: 48.86, longitude: 2.3522) }

    before { embed!(printer, laundry, far_printer, unlisted_printer) }

    it 'suggests the lieu whose text is close to the need, not the one of the usual category of the section' do
      expect(targets('poi')).to eq([printer])
    end

    it 'goes no further than 5 km' do
      expect(targets('poi')).not_to include(far_printer)
    end

    it 'leaves out a lieu that is not validated' do
      expect(targets('poi')).not_to include(unlisted_printer)
    end

    it 'suggests nothing while the need has no meaning yet, without falling back on the table' do
      Embedding.where(embeddable_type: 'Entourage', embeddable_id: solicitation.id).delete_all

      expect(targets('poi')).to be_empty
    end

    it 'keeps the fixed table when the type is not on' do
      with_env('SEMANTIC_NEED_TYPES' => '') do
        expect(targets('poi')).to eq([laundry])
      end
    end

    it 'lowers the bar for a lieu of the category of the section' do
      laundry_need = create(:solicitation, user: create(:public_user, travel_distance: 10), title: 'Laverie linge sale', description: '', section_list: ['services'], **paris)
      stale = create(:poi, name: 'Laverie linge', category_id: 43, latitude: 48.86, longitude: 2.3522)
      EmbeddingServices::Store.new.vectors_for([laundry_need, stale])
      allow(NextSteps::Need).to receive(:for).and_return(NextSteps::Need.new(
        solicitation_id: laundry_need.id, title: laundry_need.title, sections: ['services'], vector: Embedding.find_by(embeddable: laundry_need).vector.to_a
      ))

      expect(providers.candidates('poi').map(&:target)).to include(stale)
      expect(providers.candidates('poi').first.score_components).to include(section: 1)
    end
  end

  describe 'events' do
    def outing_ids
      targets('need_outing').map(&:id)
    end

    let!(:near) { create(:outing, title: 'Atelier curriculum imprimer', description: 'ici', latitude: 48.86, longitude: 2.3522, metadata: { starts_at: 3.days.from_now }) }
    let!(:online) { create(:outing, online: true, title: 'Visio curriculum imprimer', description: '', metadata: { starts_at: 4.days.from_now }) }
    let!(:far_away) { create(:outing, title: 'Atelier curriculum imprimer', description: 'ici', latitude: 45.76, longitude: 4.83, metadata: { starts_at: 3.days.from_now }) }
    let!(:unrelated) { create(:outing, title: 'Concert guitare', description: 'ici', latitude: 48.86, longitude: 2.3522, metadata: { starts_at: 3.days.from_now }) }
    let!(:beyond_horizon) { create(:outing, title: 'Atelier curriculum imprimer', description: 'ici', latitude: 48.86, longitude: 2.3522, metadata: { starts_at: 40.days.from_now }) }

    before { embed!(near, online, far_away, unrelated, beyond_horizon) }

    it 'suggests the events of the zone and the online events close in meaning' do
      expect(outing_ids).to contain_exactly(near.id, online.id)
    end

    it 'leaves out an event that is too far, unrelated, or beyond the horizon of 30 days' do
      expect(outing_ids).not_to include(far_away.id, unrelated.id, beyond_horizon.id)
    end

    it 'leaves out the events the user joined' do
      create(:join_request, user: user, joinable: Entourage.find(near.id), status: :accepted)

      expect(outing_ids).to eq([online.id])
    end

    it 'never suggests a women-only event to a man' do
      user.update!(gender: 'male')
      near.update_column(:metadata, near.metadata.stringify_keys.merge('reserved_female' => true))

      expect(outing_ids).to eq([online.id])
    end

    it 'has no distance for an online event' do
      candidate = providers.candidates('need_outing').find { |c| c.target.id == online.id }

      expect(candidate.distance_km).to be_nil
      expect(candidate.latitude).to be_nil
    end

    it 'suggests no event while the type is not on' do
      with_env('SEMANTIC_NEED_TYPES' => 'poi') do
        expect(providers.candidates('need_outing')).to be_empty
      end
    end
  end

  describe 'groups' do
    let!(:local) { create(:neighborhood, name: 'Groupe curriculum imprimer', description: 'ici', latitude: 48.86, longitude: 2.35) }
    let!(:national) { create(:neighborhood, name: 'Entraide curriculum imprimer', description: 'ici', national: true, latitude: 0, longitude: 0) }
    let!(:joined) { create(:neighborhood, name: 'Curriculum imprimer ensemble', description: 'ici', latitude: 48.86, longitude: 2.35, participants: [user]) }
    let!(:private_group) { create(:neighborhood, name: 'Curriculum imprimer privé', description: 'ici', public: false, latitude: 48.86, longitude: 2.35) }
    let!(:unrelated) { create(:neighborhood, name: 'Football quartier', description: 'ici', latitude: 48.86, longitude: 2.35) }

    before { embed!(local, national, joined, private_group, unrelated) }

    it 'suggests the groups of the zone and the national groups close in meaning' do
      expect(targets('need_neighborhood')).to contain_exactly(local, national)
    end

    it 'leaves out the groups already joined, the private ones and the unrelated ones' do
      expect(targets('need_neighborhood')).not_to include(joined, private_group, unrelated)
    end
  end

  describe 'contents' do
    let!(:close) { create(:resource, name: 'Imprimer curriculum', description: 'curriculum') }
    let!(:also_close) { create(:resource, name: 'Curriculum imprimer facilement', description: '') }
    let!(:unrelated) { create(:resource, name: 'Football quartier', description: '') }
    let!(:read) { create(:resource, name: 'Curriculum imprimer lu', description: '') }

    before do
      create(:users_resource, user: user, resource: read, watched: true)
      embed!(close, also_close, unrelated, read)
    end

    it 'offers a path of the unread contents close in meaning, even fewer than 3' do
      candidate = providers.candidates('need_content').first

      expect(candidate.kind).to eq('content_path')
      expect(candidate.target_ids).to contain_exactly(close.id, also_close.id)
    end

    it 'offers at most 3 contents' do
      extra = create_list(:resource, 3, name: 'Imprimer curriculum bis', description: '')
      embed!(*extra)

      expect(providers.candidates('need_content').first.target_ids.size).to eq(3)
    end

    it 'puts the contents pinned for the profile first' do
      also_close.update_column(:pin_offer_help, true)

      expect(providers.candidates('need_content').first.target_ids.first).to eq(also_close.id)
    end

    it 'offers nothing when no content is close enough' do
      Embedding.where(embeddable_type: 'Resource', embeddable_id: [close.id, also_close.id]).delete_all

      expect(providers.candidates('need_content')).to be_empty
    end
  end

  describe 'requests for the author of an offer' do
    let(:author) { create(:offer_help_user, travel_distance: 10) }
    let!(:offer) { create(:contribution, user: author, title: 'Je propose de l\'aide pour imprimer un curriculum', description: '', section_list: ['services'], **paris) }
    let!(:request_close) { create(:solicitation, title: 'Besoin imprimer curriculum', description: '', section_list: ['services'], latitude: 48.86, longitude: 2.3522) }
    let!(:request_unrelated) { create(:solicitation, title: 'Besoin manteau chaud', description: '', section_list: ['services'], latitude: 48.86, longitude: 2.3522) }
    let!(:old_request) { create(:solicitation, title: 'Besoin imprimer curriculum ancien', description: '', section_list: ['services'], latitude: 48.86, longitude: 2.3522, created_at: 31.days.ago) }
    let(:user) { author }

    before do
      solicitation.destroy
      EmbeddingServices::Store.new.vectors_for([offer, request_close, request_unrelated, old_request])
    end

    it 'turns the latest open offer into the need of its author' do
      expect(need).to have_attributes(source: 'contribution', solicitation_id: offer.id)
      expect(need).to be_semantic
    end

    it 'suggests the requests close to the offer' do
      expect(targets('need_request')).to eq([request_close])
    end

    it 'leaves out a request the author already answered' do
      create(:join_request, user: author, joinable: Entourage.find(request_close.id), status: :accepted)

      expect(targets('need_request')).to be_empty
    end

    it 'is off when the type is not on' do
      with_env('SEMANTIC_NEED_TYPES' => 'poi') do
        expect(need).to be_nil
      end
    end
  end

  describe 'the score' do
    it 'ranks by meaning, and breaks the ties by distance' do
      near = create(:poi, name: 'Imprimer curriculum gratuit', latitude: 48.8570, longitude: 2.3522)
      further = create(:poi, name: 'Imprimer curriculum gratuit', latitude: 48.90, longitude: 2.3522)
      embed!(near, further)

      expect(targets('poi')).to eq([near, further])
      expect(providers.candidates('poi').first.score_components).to include(meaning: be > 0.55, distance: be > 0.9)
    end
  end
end
