module NextSteps
  # Chooses the hero and the "others" of a user (design.md, decision 5):
  # 1. need mode: a recent open solicitation is answered first;
  # 2. segment mode: the first type of the segment's list that has a candidate,
  #    the type of the previous hero moved last for variety;
  # 3. fallbacks: the next papotage, then the Bonnes ondes.
  # Within a type, the best score wins (Score).
  class Selector
    SEGMENT_TYPES = {
      'Silencieux / À activer' => %w[action content_path],
      'Curieux' => %w[post_message],
      'Observateur' => %w[outing post_message smalltalk neighborhood],
      'Contributeur' => %w[outing neighborhood smalltalk],
      'Pilier' => %w[become_ambassador outing action],
      'Silencieux / Dormant' => %w[outing_nearby papotage]
    }.freeze

    DEFAULT_SEGMENT = 'Silencieux / À activer'.freeze

    # types answering a need, by section, while the meaning of the types is not on (SEMANTIC_NEED_TYPES empty)
    SOCIAL_NEED_TYPES = %w[outing neighborhood].freeze
    MATERIAL_NEED_TYPES = %w[need_contribution poi].freeze

    # Order of the types answering a need once the meaning is on: from the most direct to the most indirect
    # (PM, 10/12/2026, Q3 and Q9). A slot is the meaning version of its type when the type is in SEMANTIC_NEED_TYPES,
    # else the type as before; `content` has no earlier version, and is left out until it is on.
    MATERIAL_NEED_ORDER = %w[need_contribution poi outing content neighborhood].freeze
    SOCIAL_NEED_ORDER = %w[outing need_contribution neighborhood smalltalk content].freeze

    FALLBACK_TYPES = %w[papotage smalltalk].freeze

    OTHERS_COUNT = 3

    # strongest score component → reason code
    COMPONENT_REASONS = { distance: 'near_you', interests: 'shared_interests', popularity: 'popular' }.freeze

    Choice = Struct.new(:candidate, :type, :mode, keyword_init: true)

    attr_reader :user, :segment, :need, :now

    def initialize user, now: Time.zone.now
      @user = user
      @now = now
      @segment = EffectiveSegment.for(user)
      @need = Need.for(user, now: now)
    end

    # @param previous_kind [String, nil] kind of the previous hero, moved last for variety
    # @return [Choice, nil]
    def hero previous_kind: nil
      providers = Providers.new(user, Exclusions.new(user, placement: :hero, now: now), need: need)

      need_types.each do |type|
        candidate = providers.candidates(type).first
        return choice(candidate, type, 'need') if candidate
      end

      (segment_types(previous_kind: previous_kind) + FALLBACK_TYPES).uniq.each do |type|
        candidate = providers.candidates(type).first
        return choice(candidate, type, 'segment') if candidate
      end

      nil
    end

    # The fallbacks alone (papotage, then Bonnes ondes): used when the full
    # choice fails.
    # @return [Choice, nil]
    def fallback
      providers = Providers.new(user, Exclusions.new(user, placement: :hero, now: now))

      FALLBACK_TYPES.each do |type|
        candidate = providers.candidates(type).first
        return choice(candidate, type, 'segment') if candidate
      end

      nil
    end

    # Up to 3 suggestions, of different kinds when possible, chosen by the same
    # rules as the hero but with the exclusions of the "others".
    # @return [Array<Choice>]
    def others
      providers = Providers.new(user, Exclusions.new(user, placement: :others, now: now), need: need)
      typed = (need_types.map { |type| [type, 'need'] } + (segment_types + FALLBACK_TYPES).map { |type| [type, 'segment'] }).uniq(&:first)
      chosen = []

      # first pass: the best of each kind; second pass: fill with what is left
      [true, false].each do |one_per_kind|
        typed.each do |type, mode|
          providers.candidates(type).each do |candidate|
            break if chosen.size >= OTHERS_COUNT
            next if chosen.any? { |choice| choice.candidate.key == candidate.key }
            next if one_per_kind && chosen.any? { |choice| choice.candidate.kind == candidate.kind }
            # one date per series, whatever the type (event, papotage)
            next if candidate.series && chosen.any? { |choice| choice.candidate.series == candidate.series }

            chosen << choice(candidate, type, mode)
            break if one_per_kind
          end
        end
      end

      chosen
    end

    def segment_types previous_kind: nil
      types = SEGMENT_TYPES.fetch(segment.key) { SEGMENT_TYPES.fetch(DEFAULT_SEGMENT) }
      return types unless previous_kind

      repeated, others = types.partition { |type| Providers::KINDS.fetch(type) == previous_kind }
      others + repeated
    end

    # The first choice among the types of the need alone, nil when none has a candidate: what replaces the
    # current hero when a need is posted (Current).
    # @return [Choice, nil]
    def need_hero
      providers = Providers.new(user, Exclusions.new(user, placement: :hero, now: now), need: need)

      need_types.each do |type|
        candidate = providers.candidates(type).first
        return choice(candidate, type, 'need') if candidate
      end

      nil
    end

    def need_types
      return [] unless need
      # the author of an offer is shown the requests close to it
      return MatchingServices::Policy.need_type?('request') ? %w[need_request] : [] if need.contribution?
      return [] unless need.sections.present?

      social = need.sections.include?('social')
      return social ? SOCIAL_NEED_TYPES : MATERIAL_NEED_TYPES if MatchingServices::Policy.need_types.empty?

      (social ? SOCIAL_NEED_ORDER : MATERIAL_NEED_ORDER).filter_map { |slot| need_type_of(slot) }
    end

    private

    def need_type_of slot
      case slot
      when 'outing' then MatchingServices::Policy.need_type?('outing') ? 'need_outing' : 'outing'
      when 'neighborhood' then MatchingServices::Policy.need_type?('neighborhood') ? 'need_neighborhood' : 'neighborhood'
      when 'content' then 'need_content' if MatchingServices::Policy.need_type?('content')
      else slot
      end
    end

    def choice candidate, type, mode
      candidate.reason_codes = reason_codes(candidate, type, mode)

      Choice.new(candidate: candidate, type: type, mode: mode)
    end

    # At most two codes: the main reason, then the strongest score component
    # (design.md, decision 11).
    def reason_codes candidate, type, mode
      main = mode == 'need' ? need_reason(candidate, type) : type_reason(candidate, type)

      # the user is already in the group: the invitation to write is explanation enough (PM, 25/11/2026)
      return [main] if candidate.kind == 'post_message'

      [main, component_reason(candidate)].compact.uniq.first(2)
    end

    # a gesture has no text to answer: it keeps its own sentence
    def need_reason candidate, type
      return 'poi_for_need' if candidate.kind == 'poi'
      return 'content_for_need' if candidate.kind == 'content_path'
      return 'request_for_your_offer' if type == 'need_request'
      return type_reason(candidate, type) if candidate.kind == 'smalltalk'

      'answers_your_need'
    end

    def type_reason candidate, type
      case candidate.kind
      when 'outing'
        return 'papotage' if type == 'papotage'

        candidate.target.online? ? 'online_event' : 'upcoming_event'
      when 'neighborhood' then candidate.target.national? ? 'national_group' : 'local_group'
      when 'action' then candidate.target.entourage_type.to_s == 'contribution' ? 'help_offered' : 'neighbor_needs_help'
      when 'post_message' then 'group_member_message'
      when 'poi' then 'poi_for_need'
      else candidate.kind
      end
    end

    def component_reason candidate
      # only the components that have a reason: an offer answering a need also carries its meaning and section
      components = (candidate.score_components || {}).slice(*COMPONENT_REASONS.keys).select { |_, value| value.to_f.positive? }
      # no reason mentions the distance of a group (PM, 25/11/2026); the distance
      # still ranks the groups
      components = components.except(:distance) if candidate.kind == 'neighborhood'
      return if components.empty?

      strongest, _ = components.max_by { |component, value| Score::WEIGHTS[component] * value }
      COMPONENT_REASONS[strongest]
    end
  end
end
