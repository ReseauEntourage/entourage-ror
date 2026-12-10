require 'rails_helper'

RSpec.describe MatchingServices::Policy do
  describe 'thresholds by type' do
    it 'keeps the thresholds of the offers for a type that has none of its own' do
      expect(described_class.close_enough?(0.43, same_category: true, type: 'poi')).to be(true)
      expect(described_class.close_enough?(0.43, same_category: false, type: 'poi')).to be(false)
      expect(described_class.minimum(type: 'poi')).to eq(described_class.minimum)
    end

    it 'applies the thresholds of a calibrated type' do
      with_env('SEMANTIC_MATCHING_POI_SAME_CATEGORY_MIN' => '0.6', 'SEMANTIC_MATCHING_POI_OTHER_CATEGORY_MIN' => '0.7') do
        expect(described_class.close_enough?(0.59, same_category: true, type: 'poi')).to be(false)
        expect(described_class.close_enough?(0.61, same_category: true, type: 'poi')).to be(true)
        expect(described_class.close_enough?(0.61, same_category: false, type: 'poi')).to be(false)
        expect(described_class.minimum(type: 'poi')).to eq(0.6)
      end
    end

    it 'does not move the other types when one is calibrated' do
      with_env('SEMANTIC_MATCHING_POI_SAME_CATEGORY_MIN' => '0.9') do
        expect(described_class.close_enough?(0.5, same_category: true, type: 'outing')).to be(true)
      end
    end

    it 'refuses an unknown type' do
      expect { described_class.close_enough?(0.5, same_category: true, type: 'banana') }.to raise_error(ArgumentError)
    end
  end

  describe '.need_types' do
    it 'is empty by default: the engine behaves as before' do
      with_env('SEMANTIC_MATCHING_ENABLED' => 'true', 'SEMANTIC_NEED_TYPES' => nil) do
        expect(described_class.need_types).to eq([])
      end
    end

    it 'lists the known types only' do
      with_env('SEMANTIC_MATCHING_ENABLED' => 'true', 'SEMANTIC_NEED_TYPES' => 'poi, outing,banana') do
        expect(described_class.need_types).to eq(%w[poi outing])
        expect(described_class.need_type?('poi')).to be(true)
        expect(described_class.need_type?('content')).to be(false)
      end
    end

    it 'is switched off with the semantic matching' do
      with_env('SEMANTIC_MATCHING_ENABLED' => 'false', 'SEMANTIC_NEED_TYPES' => 'poi,outing') do
        expect(described_class.need_types).to eq([])
      end
    end
  end

  describe '.replace_hero?' do
    it 'is off by default' do
      with_env('SEMANTIC_MATCHING_ENABLED' => 'true', 'SEMANTIC_NEED_REPLACE_HERO' => nil) do
        expect(described_class.replace_hero?).to be(false)
      end
    end

    it 'needs the semantic matching on' do
      with_env('SEMANTIC_MATCHING_ENABLED' => 'false', 'SEMANTIC_NEED_REPLACE_HERO' => 'true') do
        expect(described_class.replace_hero?).to be(false)
      end

      with_env('SEMANTIC_MATCHING_ENABLED' => 'true', 'SEMANTIC_NEED_REPLACE_HERO' => 'true') do
        expect(described_class.replace_hero?).to be(true)
      end
    end
  end
end
