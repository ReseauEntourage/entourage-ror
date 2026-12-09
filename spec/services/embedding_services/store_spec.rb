require 'rails_helper'

describe EmbeddingServices::Store do
  let(:store) { described_class.new }
  let(:resource) { create(:resource, name: 'Comment aider', description: 'Les premiers pas') }
  let(:neighborhood) { create(:neighborhood, name: 'Football', description: 'Le dimanche') }
  let(:backend) { EmbeddingServices::Model.backend }

  def vector_for text
    HashingEmbeddingBackend.new.vector(text)
  end

  before { allow(backend).to receive(:call).and_call_original }

  describe '#vectors_for' do
    subject { store.vectors_for([resource, neighborhood]) }

    it 'embeds the records with the local model and stores their embeddings' do
      expect(subject.transform_values { |vector| vector.map { |value| value.round(5) } }).to eq(
        resource => vector_for("Comment aider\nLes premiers pas").map { |value| value.round(5) },
        neighborhood => vector_for("Football\nLe dimanche").map { |value| value.round(5) }
      )

      expect(backend).to have_received(:call).once.with(["Comment aider\nLes premiers pas", "Football\nLe dimanche"])
      expect(Embedding.pluck(:embeddable_type, :embeddable_id, :model)).to match_array([
        ['Resource', resource.id, EmbeddingServices::Model.id],
        ['Neighborhood', neighborhood.id, EmbeddingServices::Model.id]
      ])
      expect(Embedding.first.vector.to_a.size).to eq(768)
    end

    context 'when there are more records than rows written per statement' do
      before { stub_const('EmbeddingServices::Store::UPSERT_SLICE', 1) }

      it 'writes the embeddings in several statements' do
        expect(Embedding).to receive(:upsert_all).twice.and_call_original

        expect(subject.size).to eq(2)
        expect(Embedding.count).to eq(2)
      end
    end

    context 'when the records were already embedded' do
      before { store.vectors_for([resource, neighborhood]) }

      it 'reuses the stored embeddings' do
        expect(subject[resource]).to be_present
        expect(backend).to have_received(:call).once
      end
    end

    context 'when the text of a record changed since its embedding' do
      before do
        store.vectors_for([resource, neighborhood])
        neighborhood.update!(description: 'Le dimanche matin')
      end

      it 'embeds this record again' do
        subject

        expect(backend).to have_received(:call).with(["Football\nLe dimanche matin"])
        expect(Embedding.count).to eq(2)
      end
    end

    context 'when a record has no text' do
      let(:outing) { build(:outing, title: '', description: nil) }

      it { expect(store.vectors_for([outing])).to eq({}) }
    end

    context 'when a record is destroyed' do
      before { store.vectors_for([resource, neighborhood]) }

      it 'deletes its embedding' do
        expect { resource.destroy }.to change(Embedding, :count).by(-1)
      end
    end
  end

  describe '.similarity' do
    it { expect(described_class.similarity([0.6, 0.8], [0.8, 0.6])).to be_within(0.001).of(0.96) }
  end
end
