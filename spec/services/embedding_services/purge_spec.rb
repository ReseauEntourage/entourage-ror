require 'rails_helper'

describe EmbeddingServices::Purge do
  let(:store) { EmbeddingServices::Store.new }

  let(:open_offer) { create(:contribution, title: 'Je donne un manteau') }
  let(:old_offer) { create(:contribution, title: 'Je donne une tente', created_at: 31.days.ago) }
  let(:closed_offer) { create(:contribution, title: 'Je donne un duvet') }
  let(:coming_outing) { create(:outing, title: 'Atelier couture', metadata: { starts_at: 2.days.from_now }) }
  let(:past_outing) { create(:outing, title: 'Atelier cuisine', metadata: { starts_at: 2.days.from_now }) }
  let(:resource) { create(:resource, name: 'Comment aider') }
  let(:unlisted_poi) { create(:poi, name: 'Laverie fermée', validated: true) }
  let(:private_group) { create(:neighborhood, name: 'Groupe privé', public: true) }

  before do
    store.vectors_for([open_offer, old_offer, closed_offer, coming_outing, past_outing, resource, unlisted_poi, private_group])
    unlisted_poi.update_column(:validated, false)
    private_group.update_column(:public, false)
    closed_offer.update_column(:status, 'closed')
    past_outing.update_column(:metadata, past_outing.metadata.stringify_keys.merge('starts_at' => 1.day.ago))
    # an orphan, and the vector of a former model
    Embedding.insert({ embeddable_type: 'Neighborhood', embeddable_id: 0, model: EmbeddingServices::Model.id, digest: 'x', vector: [1] * 768 })
    Embedding.insert({ embeddable_type: 'Resource', embeddable_id: resource.id + 1, model: 'former-model', digest: 'x', vector: [1] * 768 })
  end

  it 'keeps only the embeddings that can still be used' do
    expect(described_class.call).to eq(other_model: 1, closed: 1, old_entraides: 1, past_outings: 1, content_alerts: 0, unlisted_pois: 1, private_neighborhoods: 1, orphans: 1)

    expect(Embedding.pluck(:embeddable_type, :embeddable_id)).to contain_exactly(
      ['Entourage', open_offer.id], ['Entourage', coming_outing.id], ['Resource', resource.id]
    )
  end

  describe 'the journal of the alerts' do
    let(:user) { create(:public_user) }
    let(:request) { create(:solicitation, user: user) }

    def journal action, **attributes
      ContentAlert.create!({ user: user, action_id: action.id, target_id: open_offer.id, kind: 'new_content', similarity: 0.7 }.merge(attributes))
    end

    it 'keeps the alerts of an open request' do
      journal(request, status: 'sent', sent_at: 10.days.ago)

      expect { described_class.call }.not_to change(ContentAlert, :count)
    end

    it 'deletes the alerts of a request closed more than 30 days ago, not those of a request closed recently' do
      old = create(:solicitation, user: user)
      old.update_columns(status: 'closed', updated_at: 31.days.ago)
      recent = create(:solicitation, user: user)
      recent.update_columns(status: 'closed', updated_at: 5.days.ago)
      journal(old)
      kept = journal(recent)

      expect(described_class.call).to include(content_alerts: 1)
      expect(ContentAlert.pluck(:id)).to eq([kept.id])
    end

    it 'deletes an alert 90 days after it was sent, or proposed when it never was' do
      journal(request, status: 'sent', sent_at: 91.days.ago)
      journal(request, target_id: closed_offer.id, created_at: 91.days.ago)
      kept = journal(request, target_id: past_outing.id, status: 'sent', sent_at: 20.days.ago)

      expect(described_class.call).to include(content_alerts: 2)
      expect(ContentAlert.pluck(:id)).to eq([kept.id])
    end
  end
end
