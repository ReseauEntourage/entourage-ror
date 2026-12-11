require 'rails_helper'

# The test model compares words (spec/support/embedding_backend.rb).
RSpec.describe ContentAlerts::Proposer do
  let(:paris) { { latitude: 48.86, longitude: 2.3522 } }
  let(:author) { create(:public_user, travel_distance: 10, last_sign_in_at: 1.day.ago) }
  let(:mode) { 'moderated' }
  let(:now) { Time.current }

  let!(:request) { create(:solicitation, user: author, title: 'Imprimer mon curriculum', description: '', section_list: ['services'], created_at: 4.days.ago, **paris) }
  # the author of the offer is not signed in: only the author of the request is told, unless a spec says otherwise
  let(:offer_author) { create(:public_user, last_sign_in_at: nil) }
  let!(:offer) { create(:contribution, user: offer_author, title: 'Aide imprimer curriculum gratuit', description: '', section_list: ['services'], **paris) }

  def embed! *records
    EmbeddingServices::Store.new.vectors_for(records)
  end

  def propose
    described_class.new(now: now, mode: mode).call
  end

  around do |example|
    with_env('SEMANTIC_MATCHING_ENABLED' => 'true') { example.run }
  end

  before { embed!(request, offer) }

  it 'proposes a fresh content to the author of a request close to it' do
    expect(propose).to have_attributes(proposed: 1, skipped: 0)

    expect(ContentAlert.all).to contain_exactly(
      have_attributes(user_id: author.id, action_id: request.id, target_id: offer.id, kind: 'new_content', status: 'proposed', similarity: be > 0.6)
    )
  end

  it 'proposes it once' do
    propose

    expect { propose }.not_to change(ContentAlert, :count)
  end

  it 'proposes an old content to a request that has just been published (creation)' do
    offer.update_column(:created_at, 5.days.ago)
    request.update_column(:created_at, 1.hour.ago)

    propose

    expect(ContentAlert.first).to have_attributes(kind: 'creation', target_id: offer.id)
  end

  it 'proposes nothing for a pair of which neither side is recent' do
    offer.update_column(:created_at, 3.days.ago)

    expect(propose).to have_attributes(pairs: 0, proposed: 0)
  end

  it 'asks more than the card: an offer of another category must be clearly close' do
    # one word in common out of two: 0.5, enough for the same category (0.47), not for another (0.60)
    close = create(:contribution, user: offer_author, title: 'Imprimer documents', description: '', section_list: ['equipment'], **paris)
    offer.update_column(:status, 'closed')
    embed!(close)

    expect(propose).to have_attributes(proposed: 0)

    close.section_list = ['services']
    close.save!
    expect(propose).to have_attributes(proposed: 1)
  end

  it 'never alerts a person of their own content' do
    offer.update_column(:user_id, author.id)

    expect(propose).to have_attributes(proposed: 0)
  end

  it 'leaves out a person who is not eligible (not signed in for 200 days)' do
    author.update_column(:last_sign_in_at, 200.days.ago)

    expect(propose).to have_attributes(proposed: 0)
  end

  it 'leaves out a request that is closed or older than 30 days' do
    request.update_column(:status, 'closed')
    expect(propose).to have_attributes(proposed: 0)

    request.update_columns(status: 'open', created_at: 31.days.ago)
    expect(propose).to have_attributes(proposed: 0)
  end

  it 'leaves out a content that is too far from the request' do
    offer.update_columns(latitude: 48.95, longitude: 2.3522) # about 10 km, beyond 8 km of travel

    author.update_column(:travel_distance, 5)

    expect(propose).to have_attributes(proposed: 0)
  end

  it 'does not even compare contents more than 40 km apart (the longest travel distance)' do
    offer.update_columns(latitude: 49.76, longitude: 2.3522) # about 100 km north

    expect(propose).to have_attributes(pairs: 0, proposed: 0)
  end

  it 'leaves out a request the person already answered' do
    create(:join_request, user: author, joinable: Entourage.find(offer.id), status: :accepted)

    expect(propose).to have_attributes(proposed: 0)
  end

  it 'leaves out a blocked member' do
    UserBlockedUser.create!(user_id: author.id, blocked_user_id: offer.user_id)

    expect(propose).to have_attributes(proposed: 0)
  end

  it 'keeps the closest content of a person and skips the others (capped), without carrying them over' do
    weaker = create(:contribution, user: offer_author, title: 'Imprimer curriculum', description: '', section_list: ['services'], **paris)
    stronger = create(:contribution, user: offer_author, title: 'Imprimer mon curriculum', description: '', section_list: ['services'], **paris)
    embed!(weaker, stronger)

    expect(propose).to have_attributes(proposed: 1, skipped: 2)

    expect(ContentAlert.proposed.pluck(:target_id)).to eq([stronger.id])
    expect(ContentAlert.skipped.pluck(:skipped_reason).uniq).to eq(['capped'])
  end

  it 'waits while an alert of the person is waiting for a moderator' do
    propose
    another = create(:contribution, user: offer_author, title: 'Imprimer mon curriculum vite', description: '', section_list: ['services'], **paris)
    embed!(another)

    expect(propose).to have_attributes(proposed: 0)
    expect(ContentAlert.count).to eq(1)
  end

  it 'stops after three alerts for a request' do
    3.times { |i| ContentAlert.create!(user: author, action_id: request.id, target_id: 900_000 + i, kind: 'new_content', similarity: 0.7, status: 'sent', sent_at: 10.days.ago) }

    expect(propose).to have_attributes(proposed: 0, skipped: 1)
    expect(ContentAlert.skipped.first).to have_attributes(skipped_reason: 'capped')
  end

  context 'in dry run' do
    let(:mode) { 'dry_run' }

    it 'counts and writes nothing' do
      expect(propose).to have_attributes(dry_run: true, pairs: 2, candidates: 1, proposed: 0)
      expect(ContentAlert.count).to eq(0)
    end
  end

  context 'in auto mode' do
    let(:mode) { 'auto' }

    it 'validates the alert at once' do
      propose

      expect(ContentAlert.first).to have_attributes(status: 'approved', reviewed_at: be_present, reviewed_by_id: nil)
    end
  end

  describe 'events' do
    let!(:outing) { create(:outing, title: 'Atelier imprimer curriculum gratuit', description: '', metadata: { starts_at: 3.days.from_now }, **paris) }

    before { embed!(outing) }

    it 'proposes an event close to the request' do
      offer.update_column(:status, 'closed')

      propose

      expect(ContentAlert.first).to have_attributes(target_id: outing.id, kind: 'new_content')
    end

    it 'proposes an online event, which has no place' do
      offer.update_column(:status, 'closed')
      outing.update_columns(online: true, latitude: 0, longitude: 0)

      expect(propose).to have_attributes(proposed: 1)
    end

    it 'never proposes a women-only event to a man' do
      offer.update_column(:status, 'closed')
      author.update!(gender: 'male')
      outing.update_column(:metadata, outing.metadata.stringify_keys.merge('reserved_female' => true))

      expect(propose).to have_attributes(proposed: 0)
    end

    it 'leaves out an event already started, or beyond 30 days' do
      offer.update_column(:status, 'closed')
      outing.update_column(:metadata, outing.metadata.stringify_keys.merge('starts_at' => 40.days.from_now))

      expect(propose).to have_attributes(proposed: 0)
    end
  end

  describe 'the author of an offer' do
    let(:helper) { create(:offer_help_user, travel_distance: 10, last_sign_in_at: 1.day.ago) }
    let!(:my_offer) { create(:contribution, user: helper, title: 'Aide pour imprimer un curriculum', description: '', section_list: ['services'], created_at: 6.days.ago, **paris) }
    let!(:fresh_request) { create(:solicitation, user: create(:public_user, last_sign_in_at: nil), title: 'Besoin imprimer curriculum', description: '', section_list: ['services'], **paris) }

    before do
      request.update_column(:status, 'closed')
      offer.update_column(:status, 'closed')
      embed!(my_offer, fresh_request)
    end

    it 'is told about a request close to their offer' do
      propose

      expect(ContentAlert.first).to have_attributes(user_id: helper.id, action_id: my_offer.id, target_id: fresh_request.id)
    end
  end
end
