module MatchingServices
  # When is a candidate close enough in meaning to an entraide to be suggested, and how are the close ones ranked.
  # Shared by the next steps engine (need mode) and the recommandations of an entraide (Performer).
  #
  # The meaning comes first: a candidate of another category is suggested when its text is clearly close,
  # since people sometimes pick the wrong category. The category only lowers the bar a little, and breaks ties.
  #
  # Calibrated on spec/fixtures/semantic_matching/calibration.yml (bin/rails semantic_matching:calibrate), with
  # paraphrase-multilingual-mpnet-base-v2: unrelated texts are around 0.2 (95 % below 0.40), texts that answer
  # each other around 0.58. With the values below, the right offer comes first for 17 requests out of 18 and
  # no wrong offer is suggested when a right one exists; when none exists, 3 requests out of 18 still get a
  # wrong one. To be calibrated again on real entraides labelled by the field team.
  #
  # The thresholds can be changed without a release (environment variables), to calibrate.
  module Policy
    # similarity required from a candidate of the same category (section of an entraide, interests of an
    # outing or a group, category of a place, resource pinned for the profile)
    SAME_CATEGORY_MIN = ENV.fetch('SEMANTIC_MATCHING_SAME_CATEGORY_MIN', '0.42').to_f
    # similarity required from a candidate of another category
    OTHER_CATEGORY_MIN = ENV.fetch('SEMANTIC_MATCHING_OTHER_CATEGORY_MIN', '0.55').to_f
    # added to the similarity of a candidate of the same category, to rank the close ones
    SAME_CATEGORY_BONUS = ENV.fetch('SEMANTIC_MATCHING_SAME_CATEGORY_BONUS', '0.15').to_f

    # offers older than this are not suggested for a need
    MAX_OFFER_AGE = 30.days

    # Off: the engine answers a need by the sections, as before, and no entraide is matched.
    # To turn on once semantic_matching:process_pending is scheduled and the active entraides are embedded (semantic_matching:backfill).
    def self.enabled?
      ENV['SEMANTIC_MATCHING_ENABLED'].to_s == 'true'
    end

    def self.close_enough? similarity, same_category:
      similarity.to_f >= (same_category ? SAME_CATEGORY_MIN : OTHER_CATEGORY_MIN)
    end

    # lowest similarity that can be suggested, to filter in SQL before the category is known
    def self.minimum
      [SAME_CATEGORY_MIN, OTHER_CATEGORY_MIN].min
    end

    def self.rank similarity, same_category:
      similarity.to_f + (same_category ? SAME_CATEGORY_BONUS : 0)
    end
  end
end
