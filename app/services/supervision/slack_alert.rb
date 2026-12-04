module Supervision
  # The Slack alert on the synthesis (Supervision::Overview), run after each recomputation
  # (rake supervision:refresh_overview, hourly). It talks only when something changed, so that
  # a channel that rings stays a channel that is read:
  #
  # - a red indicator that was not red at the previous run: a message at once;
  # - a source whose analysis fails for FAILING_RUNS runs in a row: the same, once (a missing
  #   analysis must not look like "nothing to report", but one failed run is just noise);
  # - one of those that is not red any more: a short "resolved" message;
  # - once a day, from RECAP_HOUR, the recap of everything still open, yellow included (a green
  #   check when there is nothing): yellow indicators wait for it, they do not need a rush.
  #
  # What is posted is the label of the indicator and a link to the page that shows the detail:
  # no figure of the detail either, because it can carry text from a provider (an error message,
  # a failure reason); and never a phone number, an e-mail address or an id.
  #
  # The previous run is kept in Redis (STATE_KEY). If it is lost, the next run tells what is red
  # again, nothing worse. If Slack can not be reached, the state is not updated: the next run
  # tries again. Without SLACK_SUPERVISION, nothing is done and nothing is remembered.
  class SlackAlert
    STATE_KEY = 'supervision:alert:state:v1'.freeze
    STATE_TTL = 7.days
    RECAP_HOUR = 9
    FAILING_RUNS = 3
    FAILING_LABEL = 'Analyse impossible'.freeze
    ICONS = { error: ':red_circle:', warning: ':large_yellow_circle:' }.freeze

    # What was done: :disabled, :unchanged, :sent or :failed.
    def self.call(result, now: Time.zone.now)
      new(result, now: now).call
    end

    def initialize(result, now:)
      @result = result
      @now = now
    end

    def call
      return :disabled unless SlackServices::SupervisionAlert.configured?

      previous = read_state
      current = state_after(previous)
      text = message(previous, current)
      SlackServices::SupervisionAlert.new(text: text).notify if text
      write_state(current)
      text ? :sent : :unchanged
    rescue StandardError => e
      Rails.logger.warn "type=supervision_alert.failed error=#{e.class}"
      :failed
    end

    private

    def key(issue)
      "#{issue.source} | #{issue.label}"
    end

    def failing?(issue)
      issue.label == FAILING_LABEL
    end

    # Reads the previous state and the issues, writes the next one.
    def state_after(previous)
      issues = @result.issues.index_by { |issue| key(issue) }
      failing = issues.select { |_, issue| failing?(issue) }.keys.index_with { |k| previous[:failing].fetch(k, 0) + 1 }

      alerting = issues.select do |k, issue|
        issue.state == :error || (failing?(issue) && failing[k] >= FAILING_RUNS)
      end

      { issues: issues, failing: failing, alerting: alerting.keys, recap_on: previous[:recap_on] }
    end

    def message(previous, current)
      issues = current[:issues]
      started = current[:alerting] - previous[:alerting]
      resolved = previous[:alerting] - current[:alerting]
      recap = recap_due?(previous)
      current[:recap_on] = @now.to_date.to_s if recap
      return if started.empty? && resolved.empty? && !recap

      sections = []
      sections << section("*#{plural(started.size, 'nouveau problème', 'nouveaux problèmes')} à traiter*", started.map { |k| line(issues[k]) }) if started.any?
      sections << section("*:white_check_mark: #{plural(resolved.size, 'problème résolu', 'problèmes résolus')}*", resolved.map { |k| resolved_line(k, previous, issues) }) if resolved.any?
      sections << recap_section(issues) if recap
      sections << "<#{overview_url}|Ouvrir la synthèse>"

      sections.join("\n\n")
    end

    def recap_due?(previous)
      @now.hour >= RECAP_HOUR && previous[:recap_on] != @now.to_date.to_s
    end

    def recap_section(issues)
      return '*Récapitulatif du jour* :white_check_mark: rien à signaler' if issues.empty?

      section("*Récapitulatif du jour : #{plural(issues.size, 'indicateur à surveiller', 'indicateurs à surveiller')}*", issues.values.map { |issue| line(issue) })
    end

    def section(title, lines)
      [title, *lines].join("\n")
    end

    def line(issue)
      "• #{ICONS.fetch(issue.state)} [#{escape(display(issue))}](#{url(issue.path)})"
    end

    # A red indicator that is only yellow now is still in the recap, which the line says.
    def resolved_line(key, previous, issues)
      "• #{escape(previous[:labels].fetch(key, key))}#{' (encore à surveiller)' if issues.key?(key)}"
    end

    # The label tells what, except for a source that can not be analyzed.
    def display(issue)
      failing?(issue) ? "#{issue.label} : #{issue.source}" : issue.label
    end

    def plural(count, one, many)
      "#{count} #{count > 1 ? many : one}"
    end

    def escape(text)
      text.to_s.gsub('&', '&amp;').gsub('<', '&lt;').gsub('>', '&gt;').tr('[]', '()')
    end

    def overview_url
      url(Rails.application.routes.url_helpers.admin_supervision_overview_path)
    end

    def url(path)
      host = ENV['ADMIN_HOST'].to_s
      "#{host.include?('localhost') ? 'http' : 'https'}://#{host}#{path}"
    end

    def read_state
      json = $redis.get(STATE_KEY)
      data = json ? JSON.parse(json) : {}

      {
        alerting: data.fetch('alerting', []),
        labels: data.fetch('labels', {}),
        failing: data.fetch('failing', {}),
        recap_on: data['recap_on']
      }
    rescue Redis::BaseError, JSON::ParserError
      { alerting: [], labels: {}, failing: {}, recap_on: nil }
    end

    def write_state(current)
      labels = current[:issues].slice(*current[:alerting]).transform_values { |issue| display(issue) }
      state = { alerting: current[:alerting], labels: labels, failing: current[:failing], recap_on: current[:recap_on] }
      $redis.set(STATE_KEY, state.to_json, ex: STATE_TTL.to_i)
    end
  end
end
