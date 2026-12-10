module NextSteps
  # A need the engine answers before the segment rules. It comes from the user's latest open solicitation of
  # less than 30 days; or, when the answer of an author of an offer is on (SEMANTIC_NEED_TYPES has `request`),
  # from the latest open offer, if it is more recent than the solicitation: the engine then suggests the
  # requests close to the offer (source 'contribution'). The chat will be able to build one too, hence a plain
  # value rather than a Solicitation.
  #
  # solicitation_id: the id of the request or the offer the need comes from.
  #
  # vector: the meaning of the solicitation (title and description), computed by
  # the local model after its creation (semantic_matching:process_pending, hourly); nil until then, or when the
  # semantic matching is off.
  Need = Struct.new(:solicitation_id, :title, :sections, :latitude, :longitude, :source, :created_at, :vector, keyword_init: true)

  class Need
    MAX_AGE = 30.days

    def self.for user, now: Time.zone.now
      solicitation = latest_open(Solicitation, user, now)
      contribution = latest_open(Contribution, user, now) if MatchingServices::Policy.need_type?('request')

      entraide = [solicitation, contribution].compact.max_by(&:created_at)
      return unless entraide

      new(
        solicitation_id: entraide.id,
        title: entraide.title,
        sections: entraide.section_list,
        latitude: entraide.latitude,
        longitude: entraide.longitude,
        source: entraide.is_a?(Contribution) ? 'contribution' : 'solicitation',
        created_at: entraide.created_at,
        vector: vector_of(entraide)
      )
    end

    def self.latest_open klass, user, now
      klass
        .where(user_id: user.id, status: :open)
        .where('entourages.created_at > ?', now - MAX_AGE)
        .reorder(created_at: :desc)
        .first
    end

    def self.vector_of solicitation
      return unless MatchingServices::Policy.enabled?

      Embedding.current.where(embeddable_type: solicitation.class.polymorphic_name, embeddable_id: solicitation.id).pick(:vector)&.to_a
    end

    def semantic?
      vector.present?
    end

    # the author of an offer, who is shown the requests close to it
    def contribution?
      source == 'contribution'
    end
  end
end
