module EmbeddingServices
  # An embedding is derived from a text written by a user: it is a personal data, kept only while it can
  # be used (GDPR, minimisation and storage limitation). The entraides are only compared while they are
  # open and less than 30 days old, the outings until they start. Closing an entraide, closing an account
  # included, also deletes its embedding at once (Matchable#forget_meaning).
  module Purge
    ENTRAIDE_MAX_AGE = MatchingServices::Policy::MAX_OFFER_AGE

    # @return [Hash] number of embeddings deleted, by reason
    def self.call now: Time.current
      {
        other_model: Embedding.where.not(model: Model.id).delete_all,
        closed: of_entourages(Entourage.unscoped.where.not(status: %w[open full])),
        old_entraides: of_entourages(Entourage.unscoped.where(group_type: :action).where('created_at < ?', now - ENTRAIDE_MAX_AGE)),
        past_outings: of_entourages(Entourage.unscoped.where(group_type: :outing).where("metadata->>'starts_at' < ?", now)),
        unlisted_pois: unlisted_pois,
        private_neighborhoods: private_neighborhoods,
        orphans: orphans
      }
    end

    def self.of_entourages scope
      Embedding.where(embeddable_type: 'Entourage', embeddable_id: scope.select(:id)).delete_all
    end

    # a lieu that is no longer validated is no longer suggested
    def self.unlisted_pois
      Embedding.where(embeddable_type: 'Poi', embeddable_id: Poi.where(validated: false).select(:id)).delete_all
    end

    def self.private_neighborhoods
      Embedding.where(embeddable_type: 'Neighborhood', embeddable_id: Neighborhood.where(public: false).select(:id)).delete_all
    end

    # the records were deleted without their callbacks, or are no longer visible (deleted groups, resources)
    def self.orphans
      { 'Entourage' => Entourage, 'Neighborhood' => Neighborhood, 'Poi' => Poi, 'Resource' => Resource }.sum do |type, model|
        Embedding.where(embeddable_type: type).where.not(embeddable_id: model.select(:id)).delete_all
      end
    end
  end
end
