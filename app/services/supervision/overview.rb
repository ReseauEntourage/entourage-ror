module Supervision
  # The synthesis of the supervision pages: only what needs an action, that is the
  # indicators that are yellow (warning) or red (error) on the other pages, so that one
  # look tells where to intervene (Admin::SupervisionController#overview).
  #
  # Every source is asked in turn, and a source that can not be analyzed is itself an
  # issue (a missing analysis must never look like "nothing to report"). The thresholds
  # stay in each dashboard: this class only reads their states and words them.
  #
  # The whole is kept in Redis for CACHE_TTL, shared by the web dynos and by the task that
  # recomputes it (lib/tasks/supervision.rake): the page is cheap to open whatever the
  # state of the database, and one computation (about the sum of the pages' costs) is paid
  # per CACHE_TTL at most. The indicators are meant to be read "now": a daily snapshot, as
  # for the emails (whose source is a slow external API), would show a problem that is
  # solved, or hide one that appeared, for hours.
  class Overview
    CACHE_TTL = 5.minutes
    # kept twice as long, so that a late task does not leave the page empty
    CACHE_KEY = 'supervision:overview:snapshot:v1'.freeze
    RANK = { error: 2, warning: 1 }.freeze

    Issue = Struct.new(:source, :state, :label, :detail, :path, keyword_init: true)
    # state: :analyzed, :failed (the analysis raised) or :missing (nothing to read yet)
    Source = Struct.new(:key, :title, :path, :status, :message, :ms, keyword_init: true)
    Result = Struct.new(:issues, :sources, :fetched_at, keyword_init: true) do
      def errors
        issues.count { |issue| issue.state == :error }
      end

      def warnings
        issues.count { |issue| issue.state == :warning }
      end

      def to_json(*)
        { fetched_at: fetched_at, issues: issues.map(&:to_h), sources: sources.map(&:to_h) }.to_json
      end

      def self.from_json(json)
        data = JSON.parse(json)

        new(
          fetched_at: Time.zone.parse(data.fetch('fetched_at')),
          issues: data.fetch('issues').map { |h| Issue.new(**h.symbolize_keys.merge(state: h['state'].to_sym)) },
          sources: data.fetch('sources').map { |h| Source.new(**h.symbolize_keys.merge(key: h['key'].to_sym, status: h['status'].to_sym)) }
        )
      end
    end

    # [key, title, path helper, the dashboard (nil: read from a snapshot), the method that words its issues]
    SOURCES = [
      [:emails, 'Emails', :admin_super_admin_emails_path, nil, :emails_issues],
      [:sms, 'SMS', :admin_supervision_sms_path, SmsDashboard, :sms_issues],
      [:push, 'Push', :admin_supervision_push_path, PushDashboard, :push_issues],
      [:openai, 'OpenAI', :admin_supervision_openai_path, OpenaiDashboard, :openai_issues],
      [:translations, 'Traductions', :admin_supervision_translations_path, TranslationsDashboard, :translations_issues],
      [:salesforce, 'Salesforce', :admin_supervision_salesforce_path, SalesforceDashboard, :salesforce_issues],
      [:activity, 'Activité', :admin_supervision_activity_path, ActivityDashboard, :activity_issues],
      [:requests, 'Temps de réponse', :admin_supervision_requests_path, RequestsDashboard, :requests_issues],
      [:database, 'Base de données', :admin_supervision_database_path, DatabaseDashboard, :database_issues]
    ].freeze

    # The snapshot of the last computation, recomputed (and stored) when missing, older
    # than CACHE_TTL, or when a refresh is requested.
    def self.call(refresh: false)
      snapshot = refresh ? nil : read_snapshot
      return snapshot if snapshot && snapshot.fetched_at > CACHE_TTL.ago

      new.call.tap { |result| write_snapshot(result) }
    end

    # What is stored, however old (nil when there is nothing).
    def self.read_snapshot
      json = $redis.get(CACHE_KEY)
      json && Result.from_json(json)
    rescue Redis::BaseError, JSON::ParserError, ArgumentError, KeyError => e
      Rails.logger.warn "type=supervision_overview.read_snapshot_failed error=#{e.class}"
      nil
    end

    def self.write_snapshot(result)
      $redis.set(CACHE_KEY, result.to_json, ex: (CACHE_TTL * 2).to_i)
    rescue Redis::BaseError => e
      Rails.logger.warn "type=supervision_overview.write_snapshot_failed error=#{e.class}"
    end

    def call
      issues = []
      sources = SOURCES.map do |key, title, path_helper, dashboard, words|
        path = routes.public_send(path_helper)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        source = Source.new(key: key, title: title, path: path, status: :analyzed)

        begin
          result = dashboard ? dashboard.call : emails_snapshot
          if result
            issues.concat(send(words, result).map { |issue| issue.tap { |i| i.source = title; i.path = path } })
          else
            source.status = :missing
            source.message = "Aucun relevé : ouvrir la page pour le calculer."
          end
        rescue StandardError => e
          Rails.logger.warn "type=supervision_overview.source_failed source=#{key} error=#{e.class}"
          source.status = :failed
          source.message = e.is_a?(Supervision::Error) ? e.message : "analyse impossible (#{e.class})"
          issues << Issue.new(source: title, state: :warning, label: 'Analyse impossible', detail: source.message, path: path)
        end

        source.tap { |s| s.ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round }
      end

      Result.new(issues: issues.sort_by.with_index { |issue, index| [-RANK.fetch(issue.state), index] }, sources: sources, fetched_at: Time.zone.now)
    end

    private

    def routes
      Rails.application.routes.url_helpers
    end

    def helpers
      ApplicationController.helpers
    end

    def issue(state, label, detail)
      Issue.new(state: state, label: label, detail: detail)
    end

    def actionable?(state)
      RANK.key?(state)
    end

    # The emails are read from their daily snapshot: asking Mailjet here would make the
    # overview as slow as its API.
    def emails_snapshot
      MailjetDashboardService.read_snapshot
    end

    # Only the campaigns of the registry: one that is not (MailCampaigns) is listed on the emails
    # page, not worth an alert.
    def emails_issues(result)
      result.rows.reject { |row| row.unregistered || row.state == :ok }.map do |row|
        next silent_campaign_issue(row) if row.state == :silent

        detail = "#{row.last_run_failed} échec(s) sur #{row.last_run_total} au dernier envoi (#{helpers.sv_time(row.last_sent_at)})"
        detail += " : #{row.last_failure_reason}" if row.last_failure_reason.present?
        issue(row.state, "Campagne #{row.name}", detail)
      end
    end

    def silent_campaign_issue(row)
      expected = "attendu au moins tous les #{(row.silence_after.to_i / 1.day).round} jours"
      detail = row.last_sent_at ? "Dernier envoi #{helpers.sv_time(row.last_sent_at)}, #{expected}" : "Jamais envoyée, #{expected}"
      issue(:warning, "Campagne #{row.name} : aucun envoi récent", detail)
    end

    def sms_issues(result)
      return [] unless actionable?(result.state)

      detail =
        if result.last_24h_total.zero?
          "Aucun SMS envoyé en 24 h (dernier : #{helpers.sv_time(result.last_sent_at)})"
        else
          "#{result.last_24h_failed} échec(s) sur #{result.last_24h_total} SMS en 24 h (dernier échec : #{helpers.sv_time(result.last_failure_at)})"
        end

      [issue(result.state, 'SMS', detail)]
    end

    def push_issues(result)
      return [] unless actionable?(result.state)

      if result.stuck
        queue = "#{helpers.number_with_delimiter(result.queue_size)}#{'+' if result.queue_capped}"
        return [issue(:error, 'Notifications bloquées', "#{queue} en attente, la plus ancienne depuis #{helpers.sv_time(result.oldest_waiting_at)} : Rpush ne les envoie plus ?")]
      end

      attempts = result.lines.sum { |line| line.delivered + line.recipient_failed + line.other_failed }
      return [issue(result.state, 'Push', 'Aucune notification envoyée en 24 h')] if attempts.zero?

      cause = result.errors.find { |error| !error.recipient }
      detail = "#{result.lines.sum(&:other_failed)} échec(s) sur #{attempts} en 24 h, hors appareils invalides"
      detail += " : #{cause.platform}, #{cause.code} #{cause.description}" if cause

      [issue(result.state, 'Push', detail)]
    end

    def openai_issues(result)
      result.lines.select { |line| actionable?(line.state) }.map do |line|
        cause = result.errors.find { |error| error.module_type == line.module_type }
        detail = "#{line.error} échec(s) et #{line.stuck} bloquée(s) sur #{line.total} requêtes en 7 jours ; dernière réussite : #{line.last_success_at ? helpers.sv_time(line.last_success_at) : 'jamais'}"
        detail += " (#{cause.message})" if cause

        issue(line.state, "OpenAI, module #{line.module_type}", detail)
      end
    end

    def translations_issues(result)
      return [] unless actionable?(result.state)

      parts = []
      parts << "#{result.recent_failed} traduction(s) totalement vide(s) sur les #{result.recent_total} dernières" if result.recent_failed.positive?
      partial = result.recent_incomplete - result.recent_failed
      parts << "#{partial} incomplète(s)" if partial.positive?
      parts << "#{result.messages.missing} message(s) récent(s) sans traduction sur #{result.messages.total}" if result.messages.missing.positive?
      parts << "file d'attente en retard (#{helpers.sv_duration(result.queue.latency)})" if result.queue && result.queue.latency > TranslationsDashboard::QUEUE_LATENCY_LIMIT
      parts << 'aucune traduction à analyser' if result.recent_total.zero?

      [issue(result.state, 'Traductions', parts.join(' ; ').presence || 'voir la page')]
    end

    def salesforce_issues(result)
      return [] unless actionable?(result.state)

      cause = result.groups.first
      detail = "#{result.total} enregistrement(s) non synchronisé(s), dont #{result.last_24h} sur 24 h"
      detail += " ; cause principale : #{cause.error_class}, #{cause.reason} (#{cause.count})" if cause

      [issue(result.state, 'Synchronisation Salesforce', detail)]
    end

    def activity_issues(result)
      result.metrics.select { |metric| actionable?(metric.state) }.map do |metric|
        issue(metric.state, "Activité : #{metric.label.downcase}", "hier #{metric.yesterday} pour #{metric.reference.round(1)} en moyenne ce jour de la semaine (#{metric.ratio} %)")
      end
    end

    def requests_issues(result)
      labels = { 'api' => 'API', 'admin' => 'Back-office' }

      result.summaries.select { |summary| labels.key?(summary.kind) && actionable?(summary.state) }.map do |summary|
        stats = summary.stats
        issue(summary.state, "Temps de réponse : #{labels[summary.kind]}",
              "p95 #{helpers.sv_limit(stats.percentile(0.95))}, moyenne #{helpers.sv_mean(stats.mean_ms)}, #{helpers.sv_percent(stats.errors, stats.requests)} d'erreurs 5xx sur #{helpers.number_with_delimiter(stats.requests)} requêtes en 24 h")
      end
    end

    def database_issues(result)
      result.checks.select { |check| actionable?(check.state) }.map do |check|
        issue(check.state, "Base de données : #{check.title.downcase}", check.summary)
      end
    end
  end
end
