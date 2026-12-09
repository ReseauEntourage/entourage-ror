require 'rails_helper'

describe MatchingServices::Performer do
  let(:paris) { { latitude: 48.86, longitude: 2.35 } }
  let(:user) { create(:ask_for_help_user) }
  let(:helper) { create(:offer_help_user) }

  # the test model compares words (spec/support/embedding_backend.rb)
  let!(:action) { create(:solicitation, user: user, title: 'Besoin d\'un manteau chaud', description: 'Pour cet hiver', section_list: ['clothes'], **paris) }
  let!(:coat) { create(:contribution, user: helper, title: 'Je donne un manteau chaud', section_list: ['clothes'], latitude: 48.865, longitude: 2.355) }
  # as close in meaning as the coat, in another category: the category breaks the tie
  let!(:jacket) { create(:contribution, user: helper, title: 'Manteau chaud à donner', section_list: ['equipment'], latitude: 48.865, longitude: 2.355) }
  let!(:guitar) { create(:contribution, user: helper, title: 'Cours de guitare', section_list: ['clothes'], latitude: 48.865, longitude: 2.355) }
  let!(:outing) { create(:outing, :outing_class, user: helper, title: 'Atelier tricot', **paris) }

  let(:openai_request) { create(:openai_request, instance: action, instance_class: 'Solicitation', module_type: 'matching') }

  before { allow(OpenAI::Client).to receive(:new) }

  subject { described_class.new(openai_request: openai_request).perform }

  def matchings
    Matching.where(instance: action).order(:position).map { |matching| [matching.match_id, matching.position, matching.explanation] }
  end

  it 'recommands the candidates close in meaning, whatever their category, and leaves out the others' do
    subject

    expect(matchings).to eq([
      [coat.id, 0, 'À 700 m · même catégorie que votre action'],
      [jacket.id, 1, 'À 700 m']
    ])
    expect(Matching.where(instance: action).pluck(:score)).to all(be_between(0, 1))
  end

  it 'never calls OpenAI' do
    subject

    expect(OpenAI::Client).not_to have_received(:new)
  end

  it 'records the run on the openai_request' do
    subject

    expect(openai_request.reload.status).to eq('success')
    expect(openai_request.error).to be_nil
    expect(openai_request.run_starts_at).to be_present
    expect(openai_request.run_ends_at).to be_present

    response = JSON.parse(openai_request.response)
    expect(response['engine']).to eq('local')
    expect(response['model']).to eq(EmbeddingServices::Model.id)
    expect(response['candidates']).to include('contribution' => 3, 'outing' => 1)
    expect(response['recommandations'].first).to include('type' => 'contribution', 'id' => coat.id.to_s)
    expect(openai_request.response_instance.display_result).to eq(2)
    expect(openai_request.response_valid?).to be(true)
  end

  it 'embeds the action and its candidates' do
    subject

    expect(Embedding.where(embeddable_type: 'Entourage').pluck(:embeddable_id)).to include(action.id, coat.id, jacket.id, guitar.id, outing.id)
  end

  context 'when the matching runs again' do
    before do
      described_class.new(openai_request: openai_request).perform
      jacket.update!(title: 'Cours de cuisine')
    end

    it 'replaces the previous matchings' do
      subject

      expect(matchings.map(&:first)).to eq([coat.id])
    end
  end

  context 'when no candidate is close enough' do
    before { [coat, jacket].each(&:destroy) }

    it 'saves no matching and says why' do
      subject

      expect(matchings).to be_empty
      expect(openai_request.reload.status).to eq('success')
      expect(openai_request.error).to eq('No candidate close enough')
    end
  end
end
