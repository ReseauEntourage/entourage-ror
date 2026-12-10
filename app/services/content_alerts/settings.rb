module ContentAlerts
  # The settings of the alerts about a new content (design.md of add-new-content-alerts), read from the environment
  # at each use, so that they change without a release.
  module Settings
    # off (default): nothing is proposed nor sent
    # dry_run: counts what would be proposed, writes nothing (totals only, in the application log)
    # moderated: proposes, a moderator validates before the sending
    # auto: proposes and validates at once
    MODES = %w[off dry_run moderated auto].freeze

    # an alert is proposed for a pair of which one side is more recent than this
    WINDOW = 24.hours
    # an alert nobody validated, or that could not be sent, expires after this
    EXPIRY = 48.hours
    # pairs read per relation and per run
    MAX_PAIRS = 200
    # the alert is only worth sending when it is clearly close: the margin is added to the threshold of the type
    DEFAULT_MARGIN = 0.05

    class << self
      def mode
        value = ENV.fetch('SEMANTIC_ALERTS_MODE', 'off').to_s
        MODES.include?(value) ? value : 'off'
      end

      # the alerts need the semantic matching, whatever the mode
      def active?
        MatchingServices::Policy.enabled? && mode != 'off'
      end

      def margin
        ENV.fetch('SEMANTIC_ALERT_MARGIN', DEFAULT_MARGIN).to_f
      end

      def daily_cap
        Integer(ENV.fetch('SEMANTIC_ALERT_DAILY_CAP', 1))
      end

      def weekly_cap
        Integer(ENV.fetch('SEMANTIC_ALERT_WEEKLY_CAP', 2))
      end

      def per_action_cap
        Integer(ENV.fetch('SEMANTIC_ALERT_PER_ACTION_CAP', 3))
      end

      # [first hour, hour after the last], Paris time: "9-20" is 9:00 to 19:59
      def hours
        first, last = ENV.fetch('SEMANTIC_ALERT_HOURS', '9-20').split('-').map { |hour| Integer(hour) }

        [first, last]
      end

      def sending_hour? time
        first, last = hours
        hour = time.in_time_zone(ContentAlert::TIME_ZONE).hour

        hour >= first && hour < last
      end

      # similarity required from a content of a type, once the margin is added
      def minimum type, same_category:
        threshold = same_category ? MatchingServices::Policy.same_category_min(type) : MatchingServices::Policy.other_category_min(type)

        threshold + margin
      end

      def close_enough? similarity, type:, same_category:
        similarity.to_f >= minimum(type, same_category: same_category)
      end
    end
  end
end
