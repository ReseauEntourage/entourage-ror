require 'rails_helper'

# Le parcours de contenus d'un besoin compte de 1 à 3 lectures (change add-need-suggestions) ; l'accueil de
# l'ancien parcours en avait toujours 3. Les applications lisent `targets` : sa taille varie désormais.
RSpec.describe V1::NextStepSerializer do
  let(:user) { create(:public_user) }

  def hero resources
    create(:next_step, user: user, kind: 'content_path', mode: 'need', target_type: 'Resource', target_ids: resources.map(&:id), reason_codes: ['content_for_need'])
  end

  def serialized item, **options
    described_class.new(item, user: user, **options).as_json.deep_stringify_keys
  end

  [1, 2, 3].each do |count|
    it "serializes a hero path of #{count} content#{'s' if count > 1}, in order" do
      resources = create_list(:resource, count)

      json = serialized(hero(resources))

      expect(json).to include('kind' => 'content_path', 'mode' => 'need', 'placement' => 'hero', 'target' => nil)
      expect(json['targets'].map { |resource| resource['id'] }).to eq(resources.map(&:id))
    end
  end

  it 'leaves out a content that was removed, without failing' do
    resources = create_list(:resource, 2)
    step = hero(resources)
    resources.last.destroy

    expect(serialized(step)['targets'].map { |resource| resource['id'] }).to eq([resources.first.id])
  end

  it 'serializes an "other" of a path of one content, with the title of the need' do
    resource = create(:resource)
    candidate = NextSteps::Candidate.new(kind: 'content_path', target_type: 'Resource', target_ids: [resource.id], reason_codes: ['content_for_need'])
    choice = NextSteps::Selector::Choice.new(candidate: candidate, type: 'need_content', mode: 'need')

    json = serialized(choice, need_title: 'Un manteau chaud')

    expect(json).to include('kind' => 'content_path', 'placement' => 'others', 'id' => nil, 'expires_at' => nil)
    expect(json['targets'].map { |item| item['id'] }).to eq([resource.id])
    expect(json['reasons'].map { |reason| reason['text'] }).to eq(['Ces lectures peuvent vous aider pour votre demande « Un manteau chaud ».'])
  end

  it 'gives no targets to a suggestion that is not a path' do
    json = serialized(create(:next_step, user: user, kind: 'smalltalk'))

    expect(json['targets']).to be_nil
  end
end
