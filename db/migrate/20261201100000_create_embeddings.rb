# One embedding per record (entraide, outing, neighborhood, point of interest, resource): the meaning of
# its text, computed on our servers by a local model (EmbeddingServices::Model), stored with pgvector.
#
# A first version of this table (real[], 512 dimensions, computed by OpenAI) ran on preprod only: it is
# replaced. Embeddings are derived data, recomputed on demand, so nothing is lost by dropping them.
#
# The vector has no fixed dimension, so that the model can be changed (EMBEDDING_MODEL) without a
# migration: the vectors of the former model are recomputed and purged (model column).
#
# No vector index: the similarities are computed on candidates already filtered in SQL (zone, dates,
# visibility), a few dozen rows. An HNSW index will be added with the first query that searches the
# whole table; with a dimensionless column, it is an expression index on one model, e.g.
#   CREATE INDEX ... USING hnsw ((vector::vector(768)) vector_cosine_ops) WHERE model = '...'
class CreateEmbeddings < ActiveRecord::Migration[7.1]
  def up
    enable_extension 'vector'

    drop_table :embeddings, if_exists: true

    create_table :embeddings do |t|
      t.string :embeddable_type, null: false
      t.integer :embeddable_id, null: false
      t.string :model, null: false
      t.string :digest, null: false
      t.vector :vector, null: false

      t.timestamps
    end

    add_index :embeddings, [:embeddable_type, :embeddable_id], unique: true
  end

  def down
    drop_table :embeddings
    disable_extension 'vector'
  end
end
