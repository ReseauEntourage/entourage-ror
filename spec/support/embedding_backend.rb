# The tests never load the local embedding model (270 MB, about 700 MB of memory): they use a bag of words
# hashed on the dimensions of the model. Texts sharing words are close, texts without a common word are
# orthogonal (similarity 0). Words of fewer than 4 letters and a few common words are ignored.
class HashingEmbeddingBackend
  STOP_WORDS = %w[pour vous votre vos avec dans chez mais plus elle elles nous].freeze

  def call texts
    texts.map { |text| vector(text) }
  end

  def vector text
    vector = Array.new(EmbeddingServices::Model::DIMENSIONS, 0.0)

    I18n.transliterate(text.to_s.downcase).scan(/[a-z0-9]{4,}/).reject { |word| STOP_WORDS.include?(word) }.each do |word|
      vector[Zlib.crc32(word) % vector.size] += 1.0
    end

    norm = Math.sqrt(vector.sum { |value| value * value })
    # a text without a word keeps a direction of its own rather than a null vector
    return vector.tap { |zero| zero[-1] = 1.0 } if norm.zero?

    vector.map { |value| value / norm }
  end
end

RSpec.configure do |config|
  config.before(:suite) do
    EmbeddingServices::Model.backend = HashingEmbeddingBackend.new
  end
end
