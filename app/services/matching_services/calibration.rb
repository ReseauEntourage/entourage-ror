module MatchingServices
  # Replays a labelled set of requests and offers (spec/fixtures/semantic_matching/calibration.yml by default)
  # with the current model and Policy, to choose or check the thresholds: bin/rails semantic_matching:calibrate.
  #
  # For each request, two cases:
  # - a right offer exists: is the suggested offer a right one (good), a wrong one (bad), or none (none)?
  # - no right offer exists (the right and related offers are removed): is a wrong offer suggested (wrong)?
  # Nothing is stored and no text leaves the process.
  class Calibration
    DEFAULT_PATH = Rails.root.join('spec', 'fixtures', 'semantic_matching', 'calibration.yml')

    Result = Struct.new(:requests, :right_offer_exists, :no_right_offer, :details, keyword_init: true)

    def initialize path = DEFAULT_PATH
      data = YAML.load_file(path)
      @offers = data.fetch('offers')
      @requests = data.fetch('requests')
    end

    def call
      vectors = embed
      present = Hash.new(0)
      absent = Hash.new(0)

      details = @requests.map do |request_id, request|
        others = @offers.keys - Array(request['related'])
        pick = suggest(request, request_id, others, vectors)
        outcome = pick.nil? ? :none : (request['relevant'].include?(pick) ? :good : :bad)
        present[outcome] += 1

        wrong = suggest(request, request_id, others - request['relevant'], vectors)
        absent[wrong ? :wrong : :none] += 1

        { request: request['title'], suggested: pick && @offers[pick]['title'], outcome: outcome, wrong_when_absent: wrong && @offers[wrong]['title'] }
      end

      Result.new(requests: @requests.size, right_offer_exists: present, no_right_offer: absent, details: details)
    end

    private

    def embed
      keys = @offers.keys.map { |id| [:offer, id] } + @requests.keys.map { |id| [:request, id] }
      texts = @offers.values.map { |offer| text(offer) } + @requests.values.map { |request| text(request) }

      keys.zip(EmbeddingServices::Model.embed(texts)).to_h
    end

    def text item
      [item['title'], item['description']].map(&:to_s).map(&:strip).reject(&:empty?).join("\n")
    end

    def suggest request, request_id, offer_ids, vectors
      close = offer_ids.filter_map do |offer_id|
        similarity = EmbeddingServices::Store.similarity(vectors[[:request, request_id]], vectors[[:offer, offer_id]])
        same = @offers[offer_id]['section'] == request['section']

        [offer_id, Policy.rank(similarity, same_category: same)] if Policy.close_enough?(similarity, same_category: same)
      end

      close.max_by(&:last)&.first
    end
  end
end
