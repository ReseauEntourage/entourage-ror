module NextSteps
  # The candidates of each suggestion type, already filtered by the exclusions
  # and ranked by the score (design.md, decisions 5, 6 and 12).
  class Providers
    # candidates read from the database per type, before ranking
    LIMIT = 50

    # section of a need → categories of lieux solidaires, in order of preference
    # (design.md, decision 12; ids of the `categories` table)
    SECTION_POI_CATEGORIES = {
      'services' => [43, 5, 63], # Laver son linge, S'orienter, Bagageries
      'clothes' => [61, 62], # Vêtements, matériel ; Boîtes à dons
      'equipment' => [61, 62],
      'hygiene' => [42, 40, 6] # Douches, Toilettes, S'occuper de soi
    }.freeze

    # a lieu solidaire further than this is not suggested, whatever the travel distance of the person
    POI_MAX_DISTANCE_KM = 5

    # NextStep kind of each type
    KINDS = {
      'outing' => 'outing',
      'outing_nearby' => 'outing',
      'papotage' => 'outing',
      'neighborhood' => 'neighborhood',
      'action' => 'action',
      'need_contribution' => 'action',
      'content_path' => 'content_path',
      'smalltalk' => 'smalltalk',
      'post_message' => 'post_message',
      'become_ambassador' => 'become_ambassador',
      'poi' => 'poi',
      # the types of a need answered by meaning (design.md of add-need-suggestions): same kinds as the segment's,
      # so the apps show them as they do
      'need_outing' => 'outing',
      'need_neighborhood' => 'neighborhood',
      'need_content' => 'content_path',
      'need_request' => 'action'
    }.freeze

    attr_reader :user, :exclusions, :need

    def initialize user, exclusions, need: nil
      @user = user
      @exclusions = exclusions
      @need = need
      @score = Score.new(user)
    end

    # @return [Array<Candidate>] best first
    def candidates type
      @candidates ||= {}
      @candidates[type] ||= send("#{type}_candidates")
    end

    private

    attr_reader :score

    def located?
      user.latitude.present? && user.longitude.present?
    end

    def bounding_box_sql latitude = user.latitude, longitude = user.longitude, radius_km = UserService.travel_distance(user: user)
      box = Geocoder::Calculations.bounding_box([latitude, longitude], radius_km, units: :km)

      Geocoder::Sql.within_bounding_box(*box, :latitude, :longitude)
    end

    # --- events

    # In-person events of the zone, then online events; papotages excluded.
    def outing_candidates
      one_per_series(outing_nearby_candidates + rank_outings(upcoming_outings.where(online: true).where.not(id: papotage_ids)))
    end

    # In-person events of the zone only (Dormant).
    def outing_nearby_candidates
      return [] unless located?

      rank_outings(upcoming_outings.where(online: false).where(bounding_box_sql).where.not(id: papotage_ids))
    end

    # The next papotages, soonest first: the fallback.
    def papotage_candidates
      one_per_series(upcoming_outings
        .where(id: papotage_ids)
        .limit(LIMIT)
        .map { |outing| Candidate.for_record('outing', outing, popularity: outing.number_of_people, latitude: nil, longitude: nil) })
    end

    # events starting within HORIZON only: a far event would otherwise stay
    # the hero for months (decision of 2026-11-09)
    HORIZON = 30.days

    def upcoming_outings
      outings = Outing
        .active
        .for_user(user)
        .future
        .where("entourages.metadata->>'starts_at' <= ?", exclusions.now + HORIZON)
        .where.not(user_id: user.id)
        .where(exclusions.not_joined_entourage_sql)
        .where.not(id: exclusions.excluded_target_ids('outing'))

      # same rule as groups (Neighborhood.not_reserved_female_for): no
      # women-only event for a man
      outings = outings.where("COALESCE(entourages.metadata->>'reserved_female', 'false') <> 'true'") if user.male?

      # the other dates of a series ignored less than 30 days ago are not shown,
      # nor, among the others, those of the series of the current hero
      # (NULL-safe: most events belong to no series)
      series = exclusions.excluded_series_identifiers
      outings = outings.where('entourages.recurrency_identifier IS NULL OR entourages.recurrency_identifier NOT IN (?)', series) if series.any?
      outings
    end

    # Of the dates of a recurring event (same recurrency_identifier), only the
    # nearest in time is a candidate; events without a series stay as they are.
    # The candidates keep their order (decision of 2026-11-12, task 4.10).
    def one_per_series candidates
      nearest = candidates
        .select(&:series)
        .group_by(&:series)
        .transform_values { |dates| dates.min_by { |candidate| candidate.target.starts_at.to_time } }

      candidates.select { |candidate| candidate.series.nil? || nearest[candidate.series].equal?(candidate) }
    end

    def papotage_ids
      @papotage_ids ||= Papotages.ids(Outing.active.future.where("entourages.metadata->>'starts_at' <= ?", exclusions.now + HORIZON))
    end

    def rank_outings scope
      outings = scope.limit(LIMIT).to_a
      interests = interests_by_id('Entourage', outings.map(&:id))

      score.rank(one_per_series(outings.map do |outing|
        Candidate.for_record('outing', outing,
          interest_list: interests[outing.id] || [],
          popularity: outing.number_of_people,
          latitude: outing.online? ? nil : outing.latitude,
          longitude: outing.online? ? nil : outing.longitude)
      end))
    end

    # --- groups

    # Groups of the zone; national groups on the user's interests when no
    # group of the zone fits.
    def neighborhood_candidates
      scope = Neighborhood
        .public_only
        .not_reserved_female_for(user)
        .where.not(id: exclusions.joined_neighborhood_ids + exclusions.excluded_target_ids('neighborhood'))

      local = located? ? rank_neighborhoods(scope.where(national: false).where(id: Neighborhood.inside_user_perimeter(user))) : []
      return local if local.any?

      national = scope.where(national: true)
      national = national.where(id: Neighborhood.match_at_least_one_interest(user.interest_list).select(:id)) if user.interest_list.any?

      rank_neighborhoods(national)
    end

    def rank_neighborhoods scope
      neighborhoods = scope.limit(LIMIT).to_a
      interests = interests_by_id('Neighborhood', neighborhoods.map(&:id))

      score.rank(neighborhoods.map do |neighborhood|
        Candidate.for_record('neighborhood', neighborhood,
          interest_list: interests[neighborhood.id] || [],
          popularity: neighborhood.number_of_people,
          latitude: neighborhood.national? ? nil : neighborhood.latitude,
          longitude: neighborhood.national? ? nil : neighborhood.longitude)
      end)
    end

    # --- entraides

    # Offers for a person in precarity, requests for the other profiles.
    def action_candidates
      rank_actions(user.is_ask_for_help? ? Contribution : Solicitation)
    end

    # Offers answering the need (need mode).
    # - semantic matching on: the offers of the zone, of less than 30 days, whose meaning is close to the
    #   need's, whatever their section (MatchingServices::Policy). None while the need has no meaning yet:
    #   an offer of the same section is not suggested when nothing says it answers the need;
    # - off: the offers of the need's sections, as before.
    def need_contribution_candidates
      return [] unless need&.sections.present?
      return rank_actions(Contribution, sections: need.sections) unless MatchingServices::Policy.enabled?
      return [] unless need.semantic?

      rank_actions_by_meaning(Contribution, type: 'offer')
    end

    # Requests close to the offer of the author (need mode of an offer, SEMANTIC_NEED_TYPES has `request`).
    def need_request_candidates
      return [] unless need&.contribution? && need.semantic? && MatchingServices::Policy.need_type?('request')

      rank_actions_by_meaning(Solicitation, type: 'request')
    end

    # weight of the distance in the rank of the candidates close in meaning: it only breaks ties
    MEANING_DISTANCE_WEIGHT = 0.1

    # Entraides of the zone and of less than 30 days, whose meaning is close to the need's.
    def rank_actions_by_meaning klass, type:
      return [] unless located?

      scope = klass
        .active
        .where(bounding_box_sql)
        .where('entourages.created_at >= ?', exclusions.now - MatchingServices::Policy::MAX_OFFER_AGE)
        .where.not(user_id: [user.id] + exclusions.blocked_user_ids)
        .where.not(id: exclusions.excluded_target_ids('action'))

      entraides = rows_by_meaning(scope, type)

      exclusions.joined_action_ids(entraides.map(&:id))
      exclusions.preload_private_messages(entraides.map(&:user_id))
      sections = tags_by_id('Entourage', 'sections', entraides.map(&:id))

      candidates = entraides.reject { |entraide| exclusions.answered_action?(entraide) }.filter_map do |entraide|
        same_section = (sections.fetch(entraide.id, []) & need.sections).any?
        next unless MatchingServices::Policy.close_enough?(entraide.similarity, same_category: same_section, type: type)

        meaning_candidate('action', entraide, same_section, type: type)
      end

      by_score(candidates)
    end

    # The rows of the scope that have a vector of the current model whose similarity to the need's reaches the
    # lowest threshold of the type; filtered in SQL, then checked against the exact threshold in Ruby.
    def rows_by_meaning scope, type
      similarity = Embedding.similarity_sql(need.vector)

      scope
        .joins(:embedding)
        .merge(Embedding.current)
        .where("#{similarity} >= ?", MatchingServices::Policy.minimum(type: type))
        .select("#{scope.klass.table_name}.*", "#{similarity} AS similarity")
        .reorder(Arel.sql('similarity DESC'))
        .limit(LIMIT)
        .to_a
    end

    def by_score candidates
      candidates.each_with_index.sort_by { |candidate, index| [-candidate.score, index] }.map(&:first)
    end

    # distance_km: nil for a candidate without a place (online event, national group, content)
    def meaning_candidate kind, record, same_category, type:, distance_km: :compute, interest_list: nil, popularity: nil, latitude: record.try(:latitude), longitude: record.try(:longitude)
      candidate = Candidate.for_record(kind, record, interest_list: interest_list, popularity: popularity, latitude: latitude, longitude: longitude)

      if distance_km == :compute
        distance_km = latitude.present? && longitude.present? ? Geocoder::Calculations.distance_between([user.latitude, user.longitude], [latitude, longitude], units: :km) : nil
      end

      candidate.distance_km = distance_km
      travel_distance = UserService.travel_distance(user: user).to_f
      distance = distance_km && travel_distance.positive? ? 1 - [distance_km / travel_distance, 1].min : 0

      candidate.score_components = { meaning: record.similarity.to_f.round(3), section: same_category ? 1 : 0, distance: distance }
      candidate.score = MatchingServices::Policy.rank(record.similarity, same_category: same_category) + MEANING_DISTANCE_WEIGHT * distance
      candidate
    end

    def rank_actions klass, sections: nil
      return [] unless located?

      scope = klass
        .active
        .where(bounding_box_sql)
        .where.not(user_id: [user.id] + exclusions.blocked_user_ids)
        .where.not(id: exclusions.excluded_target_ids('action'))
      scope = scope.where(id: klass.match_at_least_one_section(sections).select(:id)) if sections

      actions = scope.reorder(created_at: :desc).limit(LIMIT).to_a
      exclusions.joined_action_ids(actions.map(&:id))
      exclusions.preload_private_messages(actions.map(&:user_id))

      score.rank(actions.reject { |action| exclusions.answered_action?(action) }.map do |action|
        Candidate.for_record('action', action)
      end)
    end

    # --- contents

    # A mini-path of 3 unread contents, those pinned for the profile first, then
    # in publication order (resources have no editorial order: Resource.ordered
    # sorts on a position column that does not exist).
    def content_path_candidates
      resources = Resource.where.not(id: exclusions.excluded_resource_ids)
      ids = (resources.pin(user).order(:id).pluck(:id) + resources.order(:id).pluck(:id)).uniq.first(3)
      return [] if ids.size < 3

      [Candidate.new(kind: 'content_path', target_type: 'Resource', target_ids: ids)]
    end

    # --- gestures

    def smalltalk_candidates
      return [] if exclusions.smalltalk_recently_requested? || exclusions.excluded_gesture?('smalltalk')

      [Candidate.gesture('smalltalk')]
    end

    def become_ambassador_candidates
      return [] if exclusions.ambassador? || exclusions.excluded_gesture?('become_ambassador')

      [Candidate.gesture('become_ambassador')]
    end

    # Groups the user is a member of and never wrote in.
    def post_message_candidates
      neighborhoods = Neighborhood
        .where(id: exclusions.joined_neighborhood_ids)
        .where.not(id: exclusions.posted_neighborhood_ids + exclusions.excluded_target_ids('post_message'))
        .limit(LIMIT)
        .to_a

      score.rank(neighborhoods.map do |neighborhood|
        Candidate.for_record('post_message', neighborhood,
          popularity: neighborhood.number_of_people,
          latitude: neighborhood.national? ? nil : neighborhood.latitude,
          longitude: neighborhood.national? ? nil : neighborhood.longitude)
      end)
    end

    # --- lieux solidaires (need mode only)

    # Meaning on (SEMANTIC_NEED_TYPES has `poi`): the lieux within reach whose text is close to the need's, the
    # category of the fixed table only lowers the bar. Otherwise: the lieux of the first category of the table,
    # in order of preference, that has any.
    def poi_candidates
      return [] unless located? && need&.sections.present?
      return poi_candidates_by_meaning if MatchingServices::Policy.need_type?('poi')

      need.sections.flat_map { |section| SECTION_POI_CATEGORIES.fetch(section, []) }.uniq.each do |category_id|
        pois = Poi
          .validated
          .with_category_ids([category_id])
          .where.not(latitude: nil)
          .where(bounding_box_sql)
          .where.not(id: exclusions.excluded_target_ids('poi'))
          .distinct
          .limit(LIMIT)
          .to_a

        return score.rank(pois.map { |poi| Candidate.for_record('poi', poi) }) if pois.any?
      end

      []
    end

    # --- need: lieux, events, groups and contents by meaning (design.md of add-need-suggestions)

    def poi_candidates_by_meaning
      return [] unless need.semantic?

      radius_km = [UserService.travel_distance(user: user).to_f, POI_MAX_DISTANCE_KM].min
      scope = Poi
        .validated
        .where.not(latitude: nil)
        .where(bounding_box_sql(user.latitude, user.longitude, radius_km))
        .where.not(id: exclusions.excluded_target_ids('poi'))

      pois = rows_by_meaning(scope, 'poi')
      ActiveRecord::Associations::Preloader.new(records: pois, associations: :categories).call
      categories = pois.to_h { |poi| [poi.id, poi.categories.map(&:id)] }
      preferred = need.sections.flat_map { |section| SECTION_POI_CATEGORIES.fetch(section, []) }

      by_score(pois.filter_map do |poi|
        same_category = (categories.fetch(poi.id, []) & preferred).any?
        next unless MatchingServices::Policy.close_enough?(poi.similarity, same_category: same_category, type: 'poi')

        candidate = meaning_candidate('poi', poi, same_category, type: 'poi')
        candidate if candidate.distance_km <= radius_km
      end)
    end

    # In-person events of the zone and online events, close in meaning to the need's.
    def need_outing_candidates
      return [] unless need&.semantic? && MatchingServices::Policy.need_type?('outing')

      scope = upcoming_outings.where.not(id: papotage_ids)
      scope = located? ? scope.where(online: true).or(scope.where(online: false).where(bounding_box_sql)) : scope.where(online: true)

      outings = rows_by_meaning(scope, 'outing')
      interests = interests_by_id('Entourage', outings.map(&:id))

      one_per_series(by_score(outings.filter_map do |outing|
        same_category = (interests.fetch(outing.id, []) & user.interest_list).any?
        next unless MatchingServices::Policy.close_enough?(outing.similarity, same_category: same_category, type: 'outing')

        meaning_candidate('outing', outing, same_category, type: 'outing',
          interest_list: interests.fetch(outing.id, []), popularity: outing.number_of_people,
          latitude: outing.online? ? nil : outing.latitude, longitude: outing.online? ? nil : outing.longitude)
      end))
    end

    # Groups of the zone, and national groups, close in meaning to the need's.
    def need_neighborhood_candidates
      return [] unless need&.semantic? && MatchingServices::Policy.need_type?('neighborhood')

      scope = Neighborhood
        .public_only
        .not_reserved_female_for(user)
        .where.not(id: exclusions.joined_neighborhood_ids + exclusions.excluded_target_ids('neighborhood'))
      scope = scope.where(national: true).or(scope.where(national: false).where(id: Neighborhood.inside_user_perimeter(user))) if located?
      scope = scope.where(national: true) unless located?

      neighborhoods = rows_by_meaning(scope, 'neighborhood')
      interests = interests_by_id('Neighborhood', neighborhoods.map(&:id))

      by_score(neighborhoods.filter_map do |neighborhood|
        same_category = (interests.fetch(neighborhood.id, []) & user.interest_list).any?
        next unless MatchingServices::Policy.close_enough?(neighborhood.similarity, same_category: same_category, type: 'neighborhood')

        meaning_candidate('neighborhood', neighborhood, same_category, type: 'neighborhood',
          interest_list: interests.fetch(neighborhood.id, []), popularity: neighborhood.number_of_people,
          latitude: neighborhood.national? ? nil : neighborhood.latitude, longitude: neighborhood.national? ? nil : neighborhood.longitude)
      end)
    end

    # A mini-path of 1 to 3 unread contents close in meaning to the need's, those pinned for the profile first.
    def need_content_candidates
      return [] unless need&.semantic? && MatchingServices::Policy.need_type?('content')

      resources = rows_by_meaning(Resource.where.not(id: exclusions.excluded_resource_ids), 'resource')
      pinned = Resource.pin(user).where(id: resources.map(&:id)).pluck(:id)

      close = resources.select do |resource|
        MatchingServices::Policy.close_enough?(resource.similarity, same_category: pinned.include?(resource.id), type: 'resource')
      end
      return [] if close.empty?

      ranked = close.sort_by { |resource| -MatchingServices::Policy.rank(resource.similarity, same_category: pinned.include?(resource.id)) }.first(3)

      [Candidate.new(
        kind: 'content_path',
        target_type: 'Resource',
        target_ids: ranked.map(&:id),
        score: MatchingServices::Policy.rank(ranked.first.similarity, same_category: pinned.include?(ranked.first.id)),
        score_components: { meaning: ranked.first.similarity.to_f.round(3), section: pinned.include?(ranked.first.id) ? 1 : 0, distance: 0 }
      )]
    end

    # --- helpers

    # interests of each record, from the taggings, in one query
    def interests_by_id taggable_type, ids
      tags_by_id(taggable_type, 'interests', ids)
    end

    def tags_by_id taggable_type, context, ids
      return {} if ids.empty?

      ActsAsTaggableOn::Tagging
        .joins(:tag)
        .where(context: context, taggable_type: taggable_type, taggable_id: ids)
        .pluck(:taggable_id, 'tags.name')
        .group_by(&:first)
        .transform_values { |pairs| pairs.map(&:last) }
    end
  end
end
