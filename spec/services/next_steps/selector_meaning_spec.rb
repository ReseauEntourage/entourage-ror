require 'rails_helper'

# The order of the types answering a need, once their meaning is on (SEMANTIC_NEED_TYPES).
RSpec.describe NextSteps::Selector, 'by meaning' do
  let(:user) { create(:public_user, travel_distance: 10) }
  let(:nearby) { { latitude: 48.86, longitude: 2.3522 } }
  let(:all_types) { 'poi,outing,neighborhood,content,request' }

  def locate!
    address = create(:address, user: user, latitude: 48.8566, longitude: 2.3522, postal_code: '75001')
    user.update_column(:address_id, address.id)
    user.reload
  end

  def embed! *records
    EmbeddingServices::Store.new.vectors_for(records)
  end

  def selector
    described_class.new(user.reload)
  end

  around do |example|
    with_env('SEMANTIC_MATCHING_ENABLED' => 'true', 'SEMANTIC_NEED_TYPES' => all_types) { example.run }
  end

  before do
    locate!
    user.update_columns(first_sign_in_at: 40.days.ago, created_at: 40.days.ago)
    create(:user_segment, user: user, engagement_segment: 'Contributeur')
  end

  describe '#need_types' do
    let!(:need_material) { create(:solicitation, user: user, title: 'Imprimer mon curriculum', description: '', section_list: ['services'], **nearby) }

    it 'orders a material need: offer, lieu, event, content, group' do
      expect(selector.need_types).to eq(%w[need_contribution poi need_outing need_content need_neighborhood])
    end

    it 'orders a need of sharing time: event, offer, group, Bonnes ondes, content' do
      need_material.update!(section_list: ['social'])

      expect(selector.need_types).to eq(%w[need_outing need_contribution need_neighborhood smalltalk need_content])
    end

    it 'keeps the types as before while none is on' do
      with_env('SEMANTIC_NEED_TYPES' => '') do
        expect(selector.need_types).to eq(%w[need_contribution poi])

        need_material.update!(section_list: ['social'])
        expect(selector.need_types).to eq(%w[outing neighborhood])
      end
    end

    it 'mixes the types on and the types as before' do
      with_env('SEMANTIC_NEED_TYPES' => 'poi') do
        expect(selector.need_types).to eq(%w[need_contribution poi outing neighborhood])
      end
    end

    it 'follows the offers of a user when the matching is off' do
      with_env('SEMANTIC_MATCHING_ENABLED' => 'false') do
        expect(selector.need_types).to eq(%w[need_contribution poi])
      end
    end
  end

  describe 'a need answered by meaning' do
    let!(:need_entraide) { create(:solicitation, user: user, title: 'Imprimer mon curriculum', description: '', section_list: ['services'], **nearby) }

    let(:poi) { create(:poi, name: 'Imprimer curriculum gratuit', **nearby) }
    let(:outing) { create(:outing, title: 'Atelier curriculum imprimer', description: '', metadata: { starts_at: 3.days.from_now }, **nearby) }
    let(:resource) { create(:resource, name: 'Imprimer curriculum', description: '') }
    let(:offer) { create(:contribution, title: 'Je propose de imprimer un curriculum', description: '', section_list: ['services'], **nearby) }

    it 'proposes the offer first, then the lieu, the event and the content among the others' do
      embed!(need_entraide, offer, poi, outing, resource)
      current = NextSteps::Current.new(user.reload)

      expect(current.call.target_id).to eq(offer.id)
      expect(current.others.map { |choice| choice.candidate.kind }).to eq(%w[poi outing content_path])
    end

    it 'gives the reason of each type' do
      embed!(need_entraide, offer, poi, outing, resource)
      current = NextSteps::Current.new(user.reload)
      hero = current.call
      reasons = current.others.to_h { |choice| [choice.candidate.kind, choice.candidate.reason_codes.first] }

      expect(hero.reason_codes.first).to eq('answers_your_need')
      expect(reasons).to include('poi' => 'poi_for_need', 'outing' => 'answers_your_need', 'content_path' => 'content_for_need')
    end

    it 'leaves the segment rules to apply when nothing is close enough' do
      embed!(need_entraide)

      expect(selector.need_hero).to be_nil
      expect(selector.hero.mode).to eq('segment')
    end

    it 'proposes an event first for a need of sharing time, without reading anything else' do
      need_entraide.update!(title: 'Jouer aux echecs', section_list: ['social'])
      chess = create(:outing, title: 'Jouer echecs ensemble', description: '', metadata: { starts_at: 3.days.from_now }, **nearby)
      embed!(need_entraide, chess)

      choice = selector.hero

      expect([choice.candidate.target.id, choice.mode, choice.type]).to eq([chess.id, 'need', 'need_outing'])
    end

    it 'offers the Bonnes ondes to a need of sharing time, with their own sentence' do
      need_entraide.update!(title: 'Jouer aux echecs', section_list: ['social'])
      embed!(need_entraide)

      choice = selector.hero

      expect([choice.candidate.kind, choice.mode, choice.candidate.reason_codes]).to eq(['smalltalk', 'need', ['smalltalk']])
    end
  end

  describe 'the author of an offer' do
    let!(:offer) { create(:contribution, user: user, title: 'Aide pour imprimer un curriculum', description: '', section_list: ['services'], **nearby) }
    let!(:request) { create(:solicitation, title: 'Besoin imprimer curriculum', description: '', section_list: ['services'], **nearby) }

    it 'is proposed the request close to its offer, with a reason about the offer' do
      embed!(offer, request)
      choice = selector.hero

      expect([choice.candidate.target.id, choice.mode, choice.type, choice.candidate.reason_codes.first]).to eq([request.id, 'need', 'need_request', 'request_for_your_offer'])
    end

    it 'is not proposed a request while the type is not on' do
      embed!(offer, request)

      with_env('SEMANTIC_NEED_TYPES' => 'poi') do
        expect(selector.hero.mode).to eq('segment')
      end
    end
  end
end
