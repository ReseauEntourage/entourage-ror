require 'rails_helper'

describe EmbeddingServices::Catalog do
  subject(:catalog) { described_class.new }

  let!(:outing) { create(:outing, title: 'Atelier couture', metadata: { starts_at: 3.days.from_now }) }
  let!(:far_outing) { create(:outing, title: 'Atelier cuisine', metadata: { starts_at: 45.days.from_now }) }
  let!(:past_outing) { create(:outing, title: 'Atelier peinture', metadata: { starts_at: 3.days.from_now }) }
  let!(:group) { create(:neighborhood, name: 'Groupe couture', description: 'Se retrouver pour coudre') }
  let!(:private_group) { create(:neighborhood, name: 'Groupe privé', public: false) }
  let!(:poi) { create(:poi, name: 'Laverie solidaire') }
  let!(:unlisted_poi) { create(:poi, name: 'Laverie fermée', validated: false) }
  let!(:resource) { create(:resource, name: 'Comprendre ses droits') }
  let!(:offer) { create(:contribution, title: 'Je donne un manteau') }

  before { past_outing.update_column(:metadata, past_outing.metadata.stringify_keys.merge('starts_at' => 1.day.ago)) }

  def embedded
    Embedding.pluck(:embeddable_type, :embeddable_id)
  end

  it 'embeds what a need can be answered with' do
    expect(catalog.call).to have_attributes(embedded: 4, remaining: 0)

    expect(embedded).to contain_exactly(
      ['Entourage', outing.id], ['Neighborhood', group.id], ['Poi', poi.id], ['Resource', resource.id]
    )
  end

  it 'leaves the entraides to the matching processor' do
    catalog.call

    expect(embedded).not_to include(['Entourage', offer.id])
  end

  it 'does not compute again what is up to date' do
    catalog.call

    expect(EmbeddingServices::Model).not_to receive(:embed)
    expect(catalog.call).to have_attributes(embedded: 0, remaining: 0)
  end

  it 'embeds a record again once its text has changed' do
    catalog.call
    group.update!(description: 'Un groupe pour le tricot et la broderie')

    expect(catalog.remaining).to eq(1)
    expect { catalog.call }.to change { Embedding.find_by(embeddable: group).digest }
  end

  it 'does not pick again a record that changed but kept its text' do
    catalog.call
    group.touch

    expect(catalog.remaining).to eq(1)

    expect { catalog.call }.not_to change { Embedding.find_by(embeddable: group).digest }
    expect(catalog.remaining).to eq(0)
  end

  it 'embeds a record again when the model changes' do
    catalog.call
    Embedding.update_all(model: 'former-model')

    expect(catalog.remaining).to eq(4)
  end

  it 'stops after its time and leaves the rest for the next run' do
    result = described_class.new(max_runtime: -1.second).call

    expect(result.embedded).to eq(0)
    expect(result.remaining).to eq(4)
  end
end
