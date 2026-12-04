module SlackServices
  # Supervision alerts (Supervision::SlackAlert), posted to their own channel: the
  # SLACK_SUPERVISION variable, with the same JSON format as the other Slack variables,
  # {"url": "https://hooks.slack.com/services/...", "channel": "..."}.
  #
  # It is deliberately not shared with another webhook (SLACK_SIGNAL, SLACK_WEBHOOKS...): a
  # webhook posts to one channel, whose audience, volume and revocation are those of its
  # first use. Without the variable, nothing is sent.
  class SupervisionAlert < Notifier
    TIMEOUTS = { open_timeout: 5, read_timeout: 10 }.freeze

    def initialize(text:)
      @text = text
    end

    def self.configured?
      new(text: '').url.present?
    end

    # true when the message was posted, false when there is no webhook. Slack errors are raised:
    # the caller decides what to do (it keeps its state, so that the message is sent next time).
    def notify
      return false unless url.present?

      notifier.ping payload.merge(payload_adds)
      true
    end

    def env
      ENV['SLACK_SUPERVISION']
    end

    def payload
      { text: @text, http_options: TIMEOUTS }
    end

    def payload_adds
      { username: 'Supervision', channel: webhook('channel') }.compact
    end
  end
end
