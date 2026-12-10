module MatchingServices
  # Replays a labelled set of requests and candidates (spec/fixtures/semantic_matching/calibration.yml by default)
  # with the current model and Policy, to choose or check the thresholds: bin/rails semantic_matching:calibrate.
  #
  # The candidates are the offers, and, when the file has them, the lieux solidaires (`pois`), the events
  # (`outings`), the groups (`neighborhoods`) and the contents (`resources`): each type has its own thresholds
  # (Policy), hence its own report. A request is labelled for a type with `relevant` / `related` (offers) or
  # `relevant_pois`, `related_pois`... A candidate with the `section` of the request is of the same category.
  #
  # For each labelled request, two cases:
  # - a right candidate exists: is the suggested one a right one (good), a wrong one (bad), or none (none)?
  #   (nothing_to_find: no right one is expected, and none is suggested)
  # - no right candidate exists (the right and related ones are removed): is a wrong one suggested (wrong)?
  # Nothing is stored and no text leaves the process.
  class Calibration
    DEFAULT_PATH = Rails.root.join('spec', 'fixtures', 'semantic_matching', 'calibration.yml')

    # Policy type => [key of the candidates, suffix of the labels in a request]
    TYPES = {
      'offer' => ['offers', ''],
      'poi' => ['pois', '_pois'],
      'outing' => ['outings', '_outings'],
      'neighborhood' => ['neighborhoods', '_neighborhoods'],
      'resource' => ['resources', '_resources']
    }.freeze

    Report = Struct.new(:requests, :right_exists, :no_right, :details, keyword_init: true)

    # the report of the offers keeps the names of the first version
    Result = Struct.new(:requests, :right_offer_exists, :no_right_offer, :details, :types, keyword_init: true)

    def initialize path = DEFAULT_PATH
      data = YAML.load_file(path)
      @requests = data.fetch('requests')
      @candidates = TYPES.transform_values { |(key, _)| data[key] }.compact
      @candidates['offer'] = data.fetch('offers')
    end

    def call
      vectors = embed
      reports = @candidates.keys.to_h { |type| [type, report(type, vectors)] }
      offers = reports.fetch('offer')

      Result.new(
        requests: @requests.size,
        right_offer_exists: offers.right_exists,
        no_right_offer: offers.no_right,
        details: offers.details,
        types: reports.except('offer')
      )
    end

    private

    def report type, vectors
      _, suffix = TYPES.fetch(type)
      candidates = @candidates.fetch(type)
      present = Hash.new(0)
      absent = Hash.new(0)

      labelled = @requests.select { |_, request| request.key?("relevant#{suffix}") }

      details = labelled.map do |request_id, request|
        relevant = Array(request["relevant#{suffix}"])
        others = candidates.keys - Array(request["related#{suffix}"])
        pick = suggest(type, request, request_id, others, vectors)
        # none: a right candidate exists and none is suggested; nothing_to_find: no right candidate is expected
        # (the request is labelled with an empty list) and none is suggested
        outcome = if pick.nil? then relevant.empty? ? :nothing_to_find : :none
        else relevant.include?(pick) ? :good : :bad
        end
        present[outcome] += 1

        wrong = suggest(type, request, request_id, others - relevant, vectors)
        absent[wrong ? :wrong : :none] += 1

        { request: request['title'], suggested: pick && title(candidates[pick]), outcome: outcome, wrong_when_absent: wrong && title(candidates[wrong]) }
      end

      Report.new(requests: labelled.size, right_exists: present, no_right: absent, details: details)
    end

    # The offers, then the requests, then the other types: the model embeds by batches, whose padding moves a
    # similarity by a few thousandths, enough to flip a borderline case; this order keeps the report of the
    # offers as it was before the other types were added.
    def embed
      offers = @candidates.fetch('offer').map { |id, candidate| [['offer', id], candidate] }
      requests = @requests.map { |id, request| [[:request, id], request] }
      others = @candidates.except('offer').flat_map { |type, candidates| candidates.map { |id, candidate| [[type, id], candidate] } }
      items = offers + requests + others

      items.map(&:first).zip(EmbeddingServices::Model.embed(items.map { |_, item| text(item) })).to_h
    end

    def title item
      item['title'] || item['name']
    end

    def text item
      [title(item), item['category'], item['description']].map(&:to_s).map(&:strip).reject(&:empty?).join("\n")
    end

    def suggest type, request, request_id, candidate_ids, vectors
      candidates = @candidates.fetch(type)

      close = candidate_ids.filter_map do |candidate_id|
        similarity = EmbeddingServices::Store.similarity(vectors[[:request, request_id]], vectors[[type, candidate_id]])
        same = candidates[candidate_id]['section'] == request['section']

        [candidate_id, Policy.rank(similarity, same_category: same)] if Policy.close_enough?(similarity, same_category: same, type: type)
      end

      close.max_by(&:last)&.first
    end
  end
end
