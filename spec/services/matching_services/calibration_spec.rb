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

  it 'reads the default set' do
    expect(described_class.new.call.requests).to eq(18)
  end
end
