module ContentAlerts
  # Proposes the alerts about a new content, at each hourly run, in SQL (no model): for each pair of a request or
  # an offer and a content whose vectors are close, one of them created less than WINDOW ago (design.md of
  # add-new-content-alerts, decision 1).
  #
  #   subject (the person told)       content                       type
  #   request open < 30 days          offer of help open < 30 days  offer
  #   request open < 30 days          event to come (< 30 days)     outing
  #   offer open < 30 days            request open < 30 days        request
  #
  # "New" is read on created_at of the record, not on the date of its vector: filling the catalogue for the first
  # time starts no flood. A pair is proposed once (unique index of the journal). One alert per person per run: the
  # closest; the other pairs of that person are recorded as skipped (capped), not carried over.
  class Proposer
    MAX_AGE = MatchingServices::Policy::MAX_OFFER_AGE

    SUBJECTS = {
      'request' => "s.entourage_type = 'ask_for_help' AND s.status = 'open'",
      'offer' => "s.entourage_type = 'contribution' AND s.status = 'open'"
    }.freeze

    TARGETS = {
      'offer' => "t.group_type = 'action' AND t.entourage_type = 'contribution' AND t.status IN ('open', 'full') AND t.created_at > :since",
      'request' => "t.group_type = 'action' AND t.entourage_type = 'ask_for_help' AND t.status IN ('open', 'full') AND t.created_at > :since",
      'outing' => "t.group_type = 'outing' AND t.status IN ('open', 'full') AND t.metadata->>'starts_at' >= :now AND t.metadata->>'starts_at' <= :horizon"
    }.freeze

    # No travel distance goes beyond 40 km (UserService.travel_distance): a pair further apart than this box can
    # never be visible, whatever the person set. It is the only filter the index on the place can serve, and it
    # keeps the number of vector comparisons proportional to the neighbourhood, not to the whole country.
    LATITUDE_SPAN = 0.4
    LONGITUDE_SPAN = 0.6

    # [type of the content, kind of subject]
    RELATIONS = [%w[offer request], %w[outing request], %w[request offer]].freeze

    Result = Struct.new(:pairs, :candidates, :proposed, :skipped, :dry_run, keyword_init: true) do
      def to_s
        "pairs=#{pairs} candidates=#{candidates} proposed=#{proposed} skipped=#{skipped}#{' dry_run=true' if dry_run}"
      end
    end

    Pair = Struct.new(:action_id, :user_id, :target_id, :similarity, :created_subject, :created_target, :type, keyword_init: true) do
      def kind
        created_subject > created_target ? 'creation' : 'new_content'
      end
    end

    def initialize now: Time.current, mode: Settings.mode
      @now = now
      @mode = mode
    end

    # @return [Result]
    def call
      pairs = RELATIONS.flat_map { |type, subject| pairs_for(type, subject) }
      candidates = accepted(pairs)

      return Result.new(pairs: pairs.size, candidates: candidates.size, proposed: 0, skipped: 0, dry_run: true) if @mode == 'dry_run'

      propose(pairs, candidates)
    end

    private

    # The close pairs of one relation, closest first, that the journal does not know yet.
    def pairs_for type, subject_kind
      sql = <<~SQL.squish
        SELECT s.id AS action_id, s.user_id AS user_id, t.id AS target_id, (1 - (se.vector <=> te.vector)) AS similarity,
               s.created_at AS created_subject, t.created_at AS created_target
        FROM entourages s
        JOIN embeddings se ON se.embeddable_type = 'Entourage' AND se.embeddable_id = s.id AND se.model = :model
        JOIN entourages t ON #{TARGETS.fetch(type)}
        JOIN embeddings te ON te.embeddable_type = 'Entourage' AND te.embeddable_id = t.id AND te.model = :model
        WHERE s.group_type = 'action' AND #{SUBJECTS.fetch(subject_kind)} AND s.created_at > :since
          AND s.user_id <> t.user_id
          AND (t.online = true OR (s.latitude BETWEEN t.latitude - :lat_span AND t.latitude + :lat_span
                                   AND s.longitude BETWEEN t.longitude - :lng_span AND t.longitude + :lng_span))
          AND (s.created_at > :window OR t.created_at > :window)
          AND (1 - (se.vector <=> te.vector)) >= :minimum
          AND NOT EXISTS (
            SELECT 1 FROM content_alerts ca
            WHERE ca.action_id = s.id AND ca.target_type = 'Entourage' AND ca.target_id = t.id
          )
        ORDER BY similarity DESC
        LIMIT :limit
      SQL

      binds = {
        model: EmbeddingServices::Model.id,
        since: @now - MAX_AGE,
        window: @now - Settings::WINDOW,
        now: @now,
        horizon: @now + NextSteps::Providers::HORIZON,
        minimum: [Settings.minimum(type, same_category: true), Settings.minimum(type, same_category: false)].min,
        limit: Settings::MAX_PAIRS,
        lat_span: LATITUDE_SPAN,
        lng_span: LONGITUDE_SPAN
      }

      rows = ActiveRecord::Base.connection.select_all(ActiveRecord::Base.sanitize_sql_array([sql, binds])).to_a
      rows.map do |row|
        Pair.new(
          action_id: row['action_id'], user_id: row['user_id'], target_id: row['target_id'], similarity: row['similarity'].to_f,
          created_subject: time(row['created_subject']), created_target: time(row['created_target']), type: type
        )
      end
    end

    def time value
      value.is_a?(String) ? Time.zone.parse(value) : value
    end

    # The pairs that pass the exact threshold (same category or not, plus the margin), the eligibility of the person
    # and the visibility of the content.
    def accepted pairs
      return [] if pairs.empty?

      entraides = Entourage.unscoped.where(id: pairs.flat_map { |pair| [pair.action_id, pair.target_id] }).index_by(&:id)
      users = NextSteps::Notifications::Eligibility.users(now: @now).where(id: pairs.map(&:user_id).uniq).index_by(&:id)
      sections = tags('sections', entraides.keys)
      interests = tags('interests', entraides.keys)
      visibilities = {}

      pairs.filter_map do |pair|
        user = users[pair.user_id]
        subject = entraides[pair.action_id]
        target = entraides[pair.target_id]
        next unless user && subject && target

        same_category = if pair.type == 'outing'
          (interests.fetch(target.id, []) & user.interest_list).any?
        else
          (sections.fetch(subject.id, []) & sections.fetch(target.id, [])).any?
        end
        next unless Settings.close_enough?(pair.similarity, type: pair.type, same_category: same_category)

        visibility = visibilities[user.id] ||= Visibility.new(user, now: @now)
        next if visibility.reason(subject, target)

        pair
      end
    end

    # Writes one alert per person, the closest; the other pairs of the person are skipped.
    def propose pairs, candidates
      proposed = 0
      skipped = 0

      candidates.group_by(&:user_id).each do |user_id, user_pairs|
        # the moderator already has an alert of this person to look at, or it waits to be sent
        next if ContentAlert.where(user_id: user_id, status: %w[proposed approved]).exists?

        best, *others = user_pairs.sort_by { |pair| [-pair.similarity, -pair.created_target.to_f] }

        if capped?(best)
          record(best, status: 'skipped', skipped_reason: 'capped')
          skipped += 1
        else
          proposed += 1 if record(best, status: @mode == 'auto' ? 'approved' : 'proposed', reviewed_at: @mode == 'auto' ? @now : nil)
        end

        others.each { |pair| skipped += 1 if record(pair, status: 'skipped', skipped_reason: 'capped') }
      end

      Result.new(pairs: pairs.size, candidates: candidates.size, proposed: proposed, skipped: skipped, dry_run: false)
    end

    # three alerts at most for one request or offer, sent or waiting
    def capped? pair
      ContentAlert.where(action_id: pair.action_id, status: %w[proposed approved sent]).count >= Settings.per_action_cap
    end

    # @return [Boolean] false when the pair is already in the journal
    def record pair, attributes
      ContentAlert.create!(
        user_id: pair.user_id, action_id: pair.action_id, target_type: 'Entourage', target_id: pair.target_id,
        kind: pair.kind, similarity: pair.similarity, **attributes
      )

      true
    rescue ActiveRecord::RecordNotUnique
      false
    end

    # tags of a context, in one query: { entraide id => [names] }
    def tags context, ids
      ActsAsTaggableOn::Tagging
        .joins(:tag)
        .where(context: context, taggable_type: 'Entourage', taggable_id: ids)
        .pluck(:taggable_id, 'tags.name')
        .group_by(&:first)
        .transform_values { |pairs| pairs.map(&:last) }
    end
  end
end
