# The meaning of the text of a record, as a vector of the local model (EmbeddingServices::Model), stored
# with pgvector.
class Embedding < ApplicationRecord
  belongs_to :embeddable, polymorphic: true

  has_neighbors :vector

  # vectors of another model cannot be compared with those of the current one
  scope :current, -> { where(model: EmbeddingServices::Model.id) }

  # SQL cosine similarity between the stored vector and the given one, from -1 to 1
  def self.similarity_sql vector
    literal = "[#{vector.map { |value| Float(value) }.join(',')}]"

    Arel.sql("(1 - (embeddings.vector <=> #{connection.quote(literal)}::vector))")
  end
end
