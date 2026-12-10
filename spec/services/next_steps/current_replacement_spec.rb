require 'rails_helper'

# A new request replaces the main suggestion in progress, once per request (PM, 10/12/2026, Q2).
RSpec.describe NextSteps::Current, 'replacement by a need' do
  let(:user) { create(:public_user, travel_distance: 10) }
  let(:nearby) { { latitude: 48.86, longitude: 2.3522 } }
  let(:flag) { 'true' }

  def current
    described_class.new(user.reload)
  end

  def embed! *records
    EmbeddingServices::Store.new.vectors_for(records)
  end

  around do |example|
    with_env('SEMANTIC_MATCHING_ENABLED' => 'true', 'SEMANTIC_NEED_TYPES' => 'poi,outing,neighborhood,content', 'SEMANTIC_NEED_REPLACE_HERO' => flag) { example.run }
  end

  before do
    address = create(:address, user: user, latitude: 48.8566, longitude: 2.3522, postal_code: '75001')
    user.update_columns(address_id: address.id, first_sign_in_at: 40.days.ago, created_at: 40.days.ago)
    create(:user_segment, user: user, engagement_segment: 'Contributeur')
  end

  # the hero of the segment: the event nearby
  let!(:event) { create(:outing, title: 'Concert guitare', description: '', metadata: { starts_at: 3.days.from_now }, **nearby) }
  let!(:offer) { create(:contribution, title: 'Je propose de imprimer un curriculum', description: '', section_list: ['services'], **nearby) }

  let!(:hero) { current.call }

  let!(:request) { create(:solicitation, user: user, title: 'Imprimer mon curriculum', description: '', section_list: ['services'], **nearby) }

  it 'starts from the hero of the segment' do
    expect([hero.kind, hero.mode, hero.target_id]).to eq(['outing', 'segment', event.id])
  end

  context 'once the request has a meaning' do
    before { embed!(request, offer) }

    it 'replaces the hero by the answer to the request' do
      replacement = current.call

      expect([replacement.kind, replacement.mode, replacement.target_id, replacement.need_id]).to eq(['action', 'need', offer.id, request.id])
      expect(hero.reload.status).to eq('superseded')
      expect(NextStep.active.where(user_id: user.id).count).to eq(1)
    end

    it 'replaces only once per request' do
      replacement = current.call
      current.ignore!(replacement)

      expect { 3.times { current.call } }.not_to change { NextStep.where(mode: 'need', need_id: request.id).count }
    end

    it 'does not replace a hero the person opened' do
      NextStepInteraction.create!(user: user, next_step: hero, placement: 'hero', kind: 'tapped')

      expect(current.call.id).to eq(hero.id)
      expect(hero.reload.status).to eq('active')
    end

    it 'does not replace the hero when the replacement is off' do
      with_env('SEMANTIC_NEED_REPLACE_HERO' => 'false') do
        expect(current.call.id).to eq(hero.id)
      end
    end

    it 'does not count the replaced hero as proposed: it can come back' do
      current.call

      exclusions = NextSteps::Exclusions.new(user, placement: :hero)

      expect(exclusions.excluded_target_ids('outing')).not_to include(event.id)
    end

    it 'keeps counting an ended hero as proposed' do
      hero.expire!

      expect(NextSteps::Exclusions.new(user, placement: :hero).excluded_target_ids('outing')).to include(event.id)
    end

    it 'shows the replacement in the preview without writing anything' do
      preview = current.preview

      expect(preview).to have_attributes(state: 'to_create', previous_status: 'superseded')
      expect(preview.next_step).to have_attributes(kind: 'action', target_id: offer.id)
      expect(hero.reload.status).to eq('active')
      expect(NextStep.count).to eq(1)
    end
  end

  it 'keeps the hero while the request has no meaning yet' do
    expect(current.call.id).to eq(hero.id)
  end

  it 'replaces the hero at the first call that follows the vectorisation of the request' do
    expect(current.call.id).to eq(hero.id)

    embed!(request, offer)

    expect(current.call.target_id).to eq(offer.id)
  end

  it 'keeps the hero when nothing is close enough to the request' do
    embed!(request)

    expect(current.call.id).to eq(hero.id)
  end
end
