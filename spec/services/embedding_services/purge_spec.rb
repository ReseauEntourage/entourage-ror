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
    expect(described_class.call).to eq(other_model: 1, closed: 1, old_entraides: 1, past_outings: 1, unlisted_pois: 1, private_neighborhoods: 1, orphans: 1)

    expect(Embedding.pluck(:embeddable_type, :embeddable_id)).to contain_exactly(
      ['Entourage', open_offer.id], ['Entourage', coming_outing.id], ['Resource', resource.id]
    )
  end
end
