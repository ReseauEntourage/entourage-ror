module NextSteps
  # A need the engine answers before the segment rules. Today it comes from the
  # user's latest open solicitation of less than 30 days; the chat will be able
  # to build one too, hence a plain value rather than a Solicitation.
  #
  # vector: the meaning of the solicitation (title and description), computed by
  # the local model after its creation (semantic_matching:process_pending, hourly); nil until then, or when the
  # semantic matching is off.
  Need = Struct.new(:solicitation_id, :title, :sections, :latitude, :longitude, :source, :created_at, :vector, keyword_init: true)

  class Need
    MAX_AGE = 30.days

    def self.for user, now: Time.zone.now
      solicitation = Solicitation
        .where(user_id: user.id, status: :open)
        .where('entourages.created_at > ?', now - MAX_AGE)
        .reorder(created_at: :desc)
        .first

      return unless solicitation

      new(
        solicitation_id: solicitation.id,
        title: solicitation.title,
        sections: solicitation.section_list,
        latitude: solicitation.latitude,
        longitude: solicitation.longitude,
        source: 'solicitation',
        created_at: solicitation.created_at,
        vector: vector_of(solicitation)
      )
    end

    def self.vector_of solicitation
      return unless MatchingServices::Policy.enabled?

      Embedding.current.where(embeddable_type: solicitation.class.polymorphic_name, embeddable_id: solicitation.id).pick(:vector)&.to_a
    end

    def semantic?
      vector.present?
    end
  end
end
