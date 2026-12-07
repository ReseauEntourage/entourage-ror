require 'rails_helper'

# « Digest email hebdomadaire », « Contenu des envois », « Personnes en précarité » (4.1)
RSpec.describe NextSteps::Notifications::Content do
  let(:user) { create(:public_user, goal: 'offer_help') }
  let(:paris) { { latitude: 48.8566, longitude: 2.3522 } }
  let(:saturday) { Time.find_zone('Europe/Paris').parse('2026-12-05 15:00') }

  around { |example| with_env('MOBILE_HOST' => 'https://www.entourage.social') { example.run } }

  before do
    address = create(:address, user: user, postal_code: '75001', **paris)
    user.update_column(:address_id, address.id)
    user.reload
  end

  def hero_for target, kind:, reason_codes: []
    create(:next_step, user: user, kind: kind, target_type: target.class.base_class.name == 'Entourage' ? (kind == 'outing' ? 'Outing' : 'Action') : target.class.name,
                       target_id: target.id, reason_codes: reason_codes)
  end

  def other kind, target, reason_codes: [], target_ids: []
    candidate = NextSteps::Candidate.new(kind: kind, target: target, target_type: target && NextStep::TARGET_TYPES[kind], target_id: target&.id,
                                         target_ids: target_ids, reason_codes: reason_codes)

    NextSteps::Selector::Choice.new(candidate: candidate, type: kind, mode: 'segment')
  end

  let(:event) { create(:outing, title: 'Pique-nique', metadata: { starts_at: saturday, landscape_url: 'pique-nique.jpg' }, latitude: 48.8656, longitude: 2.3522) }
  let(:group) { create(:neighborhood, name: 'Voisins du 11e') }
  let(:action) { create(:contribution, title: 'Je prête ma perceuse', **paris) }
  let(:resource) { create(:resource) }

  describe 'a full digest' do
    subject(:variables) do
      described_class.new(
        user,
        hero: hero_for(event, kind: 'outing', reason_codes: %w[upcoming_event near_you]),
        others: [other('neighborhood', group, reason_codes: %w[local_group]), other('action', action), other('content_path', nil, target_ids: [resource.id])]
      ).variables
    end

    it 'shows the hero with its image and its reason, then the 3 others' do
      expect(variables).to include(
        subject: 'Un événement près de chez vous',
        section_title: 'Notre suggestion pour vous cette semaine',
        hero_type_label: 'Événement',
        hero_title: 'Pique-nique',
        hero_meta: 'samedi 5 décembre à 15h · à 1 km',
        hero_cta_label: "Voir l'événement",
        hero_url: "https://www.entourage.social/app/outings/#{event.uuid_v2}",
        others_title: "D'autres idées pour vous"
      )
      expect(variables[:hero_image_url]).to include('pique-nique.jpg')
      expect(variables[:hero_reason]).to eq("C'est samedi 5 décembre, une occasion de rencontrer du monde près de chez vous. C'est à 1 km de chez vous.")
      expect(variables[:others]).to eq([
        { title: 'Voisins du 11e', subtitle: 'Groupe', url: "https://www.entourage.social/app/neighborhoods/#{group.uuid_v2}", icon: "\u{1F465}" },
        { title: 'Je prête ma perceuse', subtitle: 'à 100 m', url: "https://www.entourage.social/app/contributions/#{action.uuid_v2}", icon: "\u{1F91D}" },
        { title: '3 lectures courtes pour savoir comment agir', subtitle: 'Lectures', url: "https://www.entourage.social/app/resources/#{resource.uuid_v2}", icon: "\u{1F4D6}" }
      ])
    end

    it 'takes as subject the title of the push of the same type, never « Votre prochain pas »' do
      expect(variables[:subject]).to eq(NextSteps::Notifications::PushContent.new(user, NextSteps::Notifications::Item.new(kind: 'outing', target: event)).title)
      expect(variables[:subject]).not_to include('prochain pas')
    end
  end

  it 'shows only the others that exist, without filling' do
    variables = described_class.new(user, hero: hero_for(group, kind: 'neighborhood'), others: [other('action', action), other('content_path', nil, target_ids: [resource.id])]).variables

    expect(variables[:others].size).to eq(2)
  end

  it 'shows the hero alone, without a section title for the others, when there is none' do
    variables = described_class.new(user, hero: hero_for(group, kind: 'neighborhood'), others: []).variables

    expect(variables[:others]).to eq([])
    expect(variables[:others_title]).to eq('')
  end

  it 'never shows a number of members for a group, not even through the "popular" reason' do
    create_list(:join_request, 3, joinable: group, status: JoinRequest::ACCEPTED_STATUS)
    group.update_column(:number_of_people, 12) if group.has_attribute?(:number_of_people)

    content = described_class.new(user, hero: hero_for(group, kind: 'neighborhood', reason_codes: %w[local_group popular]),
                                        others: [other('neighborhood', create(:neighborhood, national: true), reason_codes: %w[popular])])
    variables = content.variables

    expect(variables[:hero_reason]).to eq('Un groupe de personnes près de chez vous, pour échanger et s\'entraider.')
    expect(variables.to_json).not_to match(/participent|\d+ personnes|\d+ membres/)
  end

  it 'shows no distance for an online event' do
    online = create(:outing, title: 'Papotage solidaire', online: true, metadata: { starts_at: saturday }, **paris)

    variables = described_class.new(user, hero: hero_for(online, kind: 'outing', reason_codes: %w[online_event near_you]), others: [other('outing', online)]).variables

    expect(variables[:hero_meta]).to eq('samedi 5 décembre à 15h · en visio')
    expect(variables[:others].first[:subtitle]).to eq('samedi 5 décembre à 15h · en visio')
    expect(variables.to_json).not_to match(/\d+ (m|km)\b/)
  end

  describe 'a person in precarity' do
    before do
      user.update_columns(goal: 'ask_for_help', targeting_profile: nil, last_sign_in_at: 90.days.ago)
      create(:user_segment, user: user, engagement_segment: 'Silencieux', engagement_sub_segment: 'Dormant')
      user.reload
    end

    it 'uses the gentle wording, without mentioning their profile, segment or absence' do
      variables = described_class.new(user, hero: hero_for(event, kind: 'outing', reason_codes: %w[upcoming_event]), others: [other('action', action)]).variables

      expect(variables).to include(
        section_title: 'Une idée pour cette semaine',
        others_title: 'Si vous préférez autre chose',
        hero_reason: "C'est samedi 5 décembre. Vous pouvez venir comme vous êtes."
      )
      expect(variables.to_json).not_to match(/précarit|dormant|silencieu|absen|manqu|revenir|longtemps/i)
    end
  end

  it 'freezes the others as they were sent' do
    content = described_class.new(user, hero: hero_for(event, kind: 'outing'), others: [other('neighborhood', group)])

    expect(content.frozen_others).to eq([
      { kind: 'neighborhood', target_type: 'Neighborhood', target_id: group.id, target_ids: [], title: 'Voisins du 11e', subtitle: 'Groupe' }
    ])
  end
end
