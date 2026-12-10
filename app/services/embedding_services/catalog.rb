module EmbeddingServices
  # Embeds what the engine can suggest for a need: the upcoming events, the public groups, the validated lieux
  # solidaires and the contents. The home of the app reads the vectors, it never loads the model: they must exist
  # before it asks. Run at the end of MatchingServices::PendingProcessor (the entraides that wait come first,
  # their latency is the one people see), and once at the start by semantic_matching:backfill_catalog.
  #
  # The records to compute are picked in SQL (no vector, vector of another model, or vector older than the
  # record); the digest of the text (Store) still avoids computing a text that did not change. The vector of
  # such a record is touched, so that it is not picked again at each run.
  #
  # These vectors describe public contents, not people: they are not personal data (the vector of a request is).
  class Catalog
    DEFAULT_MAX_RUNTIME = 15.minutes
    SLICE = 50
    # events further away than this are not suggested for a need (NextSteps::Providers::HORIZON)
    OUTING_HORIZON = 30.days

    Result = Struct.new(:embedded, :remaining, keyword_init: true) do
      def to_s
        "embedded=#{embedded} remaining=#{remaining}"
      end
    end

    # @return [Hash{String => ActiveRecord::Relation}] the records of each kind that can be suggested
    def self.scopes now: Time.current
      {
        'outings' => Outing.active.future.where("entourages.metadata->>'starts_at' <= ?", now + OUTING_HORIZON),
        'neighborhoods' => Neighborhood.public_only,
        'pois' => Poi.validated.where.not(latitude: nil),
        'resources' => Resource.all
      }
    end

    def initialize max_runtime: DEFAULT_MAX_RUNTIME, store: Store.new
      @max_runtime = max_runtime
      @store = store
    end

    # @return [Result]
    def call
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @max_runtime
      embedded = 0

      self.class.scopes.each_value do |scope|
        pending(scope).in_batches(of: SLICE) do |batch|
          break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          embedded += embed(scope.klass, batch.to_a)
        end
      end

      Result.new(embedded: embedded, remaining: remaining)
    end

    # @return [Integer] records that still need a vector
    def remaining
      self.class.scopes.each_value.sum { |scope| pending(scope).count }
    end

    # Records of the scope without an up-to-date vector of the current model.
    def pending scope
      table = scope.klass.table_name
      type = scope.klass.polymorphic_name

      scope.unscope(:order).where(<<~SQL.squish, type, Model.id)
        NOT EXISTS (
          SELECT 1 FROM embeddings
          WHERE embeddings.embeddable_type = ? AND embeddings.embeddable_id = #{table}.id
            AND embeddings.model = ? AND embeddings.updated_at >= #{table}.updated_at
        )
      SQL
    end

    private

    # @return [Integer] vectors computed or checked
    def embed klass, records
      return 0 if records.empty?

      vectors = @store.vectors_for(records)

      # unchanged texts are not computed again: mark them as up to date
      Embedding.where(embeddable_type: klass.polymorphic_name, embeddable_id: vectors.keys.map(&:id)).update_all(updated_at: Time.current)

      vectors.size
    end
  end
end
