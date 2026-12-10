require 'rails_helper'

describe MatchingServices::Calibration do
  # the test model compares words (spec/support/embedding_backend.rb)
  let(:file) { Tempfile.new(['calibration', '.yml']) }
  let(:path) { file.path }

  before do
    File.write(path, {
      'offers' => {
        'o1' => { 'section' => 'hygiene', 'title' => 'Laver votre linge chaque semaine', 'description' => '' },
        'o2' => { 'section' => 'services', 'title' => 'Imprimer vos documents', 'description' => '' },
        'o3' => { 'section' => 'services', 'title' => 'Linge repassé', 'description' => '' }
      },
      'requests' => {
        'r1' => { 'section' => 'services', 'title' => 'Laver mon linge', 'description' => '', 'relevant' => ['o1'], 'related' => [] },
        'r2' => { 'section' => 'services', 'title' => 'Imprimer mon CV', 'description' => '', 'relevant' => ['o2'], 'related' => [] }
      }
    }.to_yaml)
  end

  after { file.close! }

  subject { described_class.new(path).call }

  it 'counts the right, wrong and missing suggestions, with and without a right offer' do
    expect(subject.requests).to eq(2)
    expect(subject.right_offer_exists).to eq(good: 2)
    expect(subject.no_right_offer).to eq(wrong: 1, none: 1)
    expect(subject.details.first).to include(request: 'Laver mon linge', suggested: 'Laver votre linge chaque semaine', wrong_when_absent: 'Linge repassé')
  end

  context 'with lieux and events' do
    before do
      data = YAML.load_file(path)
      data['pois'] = {
        'p1' => { 'section' => 'services', 'title' => 'Laverie en libre-service', 'category' => 'Laver son linge', 'description' => 'Machines pour laver le linge' },
        'p2' => { 'section' => 'services', 'title' => 'Imprimerie solidaire', 'category' => 'Imprimer', 'description' => 'Imprimer documents' }
      }
      data['outings'] = { 'e1' => { 'section' => 'social', 'title' => 'Atelier couture', 'description' => '' } }
      data['requests']['r1'].merge!('relevant_pois' => ['p1'], 'related_pois' => [], 'relevant_outings' => [], 'related_outings' => [])
      data['requests']['r2'].merge!('relevant_pois' => ['p2'], 'related_pois' => [])
      File.write(path, data.to_yaml)
    end

    it 'reports each type with its own labelled requests' do
      expect(subject.types.keys).to eq(%w[poi outing])
      expect(subject.types['poi']).to have_attributes(requests: 2, right_exists: { good: 2 }, no_right: { none: 2 })
      expect(subject.types['outing']).to have_attributes(requests: 1, right_exists: { nothing_to_find: 1 }, no_right: { none: 1 })
    end

    it 'does not change the report of the offers' do
      expect(subject.right_offer_exists).to eq(good: 2)
      expect(subject.no_right_offer).to eq(wrong: 1, none: 1)
    end

    it 'applies the thresholds of the type' do
      with_env('SEMANTIC_MATCHING_POI_SAME_CATEGORY_MIN' => '0.99') do
        expect(subject.types['poi'].right_exists).to eq(none: 2)
      end
    end
  end

  it 'reads the default set' do
    expect(described_class.new.call.requests).to eq(18)
  end
end
