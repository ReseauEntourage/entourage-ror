module MatchingServices
  # Recommandations of an entraide, computed on our servers:
  # 1. candidates selected in SQL around the place of the entraide (Candidates)
  # 2. their meaning compared with the entraide's (local embeddings, EmbeddingServices)
  # 3. only the close ones kept (Policy), ranked by meaning, distance, freshness and category (Scorer)
  # 4. explained by a template (Explanation)
  #
  # No text is sent to a third party. The former version sent the entraide and its candidates to an OpenAI
  # assistant, an API OpenAI has shut down.
  #
  # The run is recorded on the openai_request of the entraide, as the former runs were: the back-office keeps
  # its link "Voir le run du matching". The table keeps its name for now.
  class Performer
    MAX_MATCHINGS = Scorer::SHORTLIST_SIZE

    attr_reader :openai_request, :instance

    def initialize openai_request:
      @openai_request = openai_request
      @instance = openai_request.fetch_instance
    end

    def perform
      openai_request.update_columns(run_starts_at: Time.current, updated_at: Time.current)

      candidates_finder = Candidates.new(instance)
      candidates = candidates_finder.all

      vectors = EmbeddingServices::Store.new.vectors_for([instance] + candidates.map(&:record))

      return handle_failure('Action has no text to match') unless action_vector = vectors[instance]

      candidates = candidates.select { |candidate| vectors[candidate.record] }
      candidates.each do |candidate|
        candidate.similarity = EmbeddingServices::Store.similarity(action_vector, vectors[candidate.record])
        candidate.score = Scorer.score(candidate, candidates_finder.travel_distance)
      end

      shortlist = Scorer.shortlist(candidates)

      save_matchings(shortlist)
      handle_success(shortlist, candidates)
    rescue => e
      handle_failure(e.message)
    end

    private

    # a new run replaces the matchings of the previous one
    def save_matchings shortlist
      Matching.transaction do
        Matching.where(instance: instance).delete_all

        shortlist.each_with_index do |candidate, index|
          Matching.create!(
            instance: instance,
            match: candidate.record,
            score: candidate.score.round(3),
            explanation: Explanation.for(candidate),
            position: index
          )
        end
      end
    end

    def handle_success shortlist, candidates
      openai_request.update_columns(
        error: shortlist.empty? ? 'No candidate close enough' : nil,
        response: {
          engine: 'local',
          model: EmbeddingServices::Model.id,
          candidates: candidates.group_by(&:type).transform_values(&:count),
          recommandations: shortlist.map { |candidate| summary(candidate) }
        }.to_json,
        status: :success,
        run_ends_at: Time.current,
        updated_at: Time.current
      )
    end

    def handle_failure error
      openai_request.update_columns(
        error: error,
        status: :error,
        run_ends_at: Time.current,
        updated_at: Time.current
      )
    end

    def summary candidate
      {
        type: candidate.type,
        id: candidate.record.id.to_s,
        name: candidate.record.name,
        score: candidate.score.round(3),
        similarity: candidate.similarity.round(3),
        distance_km: candidate.distance_km&.round(1),
        explanation: Explanation.for(candidate)
      }
    end
  end
end
