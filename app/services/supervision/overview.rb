module Supervision
  # The synthesis of the supervision pages: only what needs an action, that is the
  # indicators that are yellow (warning) or red (error) on the other pages, so that one
  # look tells where to intervene (Admin::SupervisionController#overview).
  #
  # It computes nothing: it reads the snapshots of the analyses (Supervision::Snapshot,
  # computed in the background), the daily snapshot of the emails and the response times
  # (Redis only). It is cheap whatever the state of the database, and rebuilt at each
  # opening. A source that has no snapshot yet, whose snapshot is too old, or whose last
  # computation failed is itself an issue: a missing analysis must never look like
  # "nothing to report". The thresholds stay in each dashboard: this class only reads
  # their states and words them.
  class Overview
    RANK = { error: 2, warning: 1 }.freeze
    FAILED_LABEL = 'Analyse impossible'.freeze
    MISSING_LABEL = 'Pas encore de relevé'.freeze
    STALE_LABEL = 'Relevé ancien'.freeze

    Issue = Struct.new(:source, :state, :label, :detail, :path, keyword_init: true)
    # status: :analyzed, :stale (too old to be trusted), :failed (the last computation
    # failed) or :missing (nothing to read yet). computed_at and ms: when the snapshot was
    # computed and how long it took. cadence: how often it is recomputed (nil: read live).
    # pending_since: a computation is asked for, since then.
    Source = Struct.new(:key, :title, :path, :status, :message, :ms, :computed_at, :cadence, :pending_since, keyword_init: true)
    Result = Struct.new(:issues, :sources, :fetched_at, keyword_init: true) do
      def errors
        issues.count { |issue| issue.state == :error }
      end

      def warnings
        issues.count { |issue| issue.state == :warning }
      end

      def pending_since
        sources.filter_map(&:pending_since)
      end
    end

    # [key, title, path helper, the method that words its issues]
    SOURCES = [
      [:emails, 'Emails', :admin_super_admin_emails_path, :emails_issues],
      [:sms, 'SMS', :admin_supervision_sms_path, :sms_issues],
      [:push, 'Push', :admin_supervision_push_path, :push_issues],
      [:openai, 'OpenAI', :admin_supervision_openai_path, :openai_issues],
      [:translations, 'Traductions', :admin_supervision_translations_path, :translations_issues],
      [:salesforce, 'Salesforce', :admin_supervision_salesforce_path, :salesforce_issues],
      [:activity, 'Activité', :admin_supervision_activity_path, :activity_issues],
      [:requests, 'Temps de réponse', :admin_supervision_requests_path, :requests_issues],
      [:database, 'Base de données', :admin_supervision_database_path, :database_issues]
    ].freeze

    # request: ask for the computation of the snapshots that are missing or due (when the
    # page is opened; the scheduled task computes them itself before).
    def self.call(now: Time.zone.now, request: false)
      new(now, request: request).call
    end

    def initialize(now, request: false)
      @now = now
      @request = request
    end

    def call
      issues = []
      sources = SOURCES.map do |key, title, path_helper, words|
        path = routes.public_send(path_helper)
        source, result = read(key)
        source.key = key
        source.title = title
        source.path = path

        issues.concat(source_issues(source, result, words).map { |issue| issue.tap { |i| i.source = title; i.path = path } })

        source
      end

      Result.new(issues: issues.sort_by.with_index { |issue, index| [-RANK.fetch(issue.state), index] }, sources: sources, fetched_at: @now)
    end

    private

    # [Source (without key, title, path), the result to word (nil: none)]
    def read(key)
      case key
      when :emails then read_emails
      when :requests then read_live { RequestsDashboard.call(now: @now) }
      else read_snapshot(key)
      end
    end

    # The emails are read from their daily snapshot: asking Mailjet here would make the
    # overview as slow as its API.
    def read_emails
      daily = Snapshot::CADENCES.fetch(:daily)
      result = MailjetDashboardService.read_snapshot
      return [Source.new(status: :missing, message: 'aucun relevé : la tâche quotidienne rake mailjet_dashboard:refresh_dashboard ne l’a pas calculé', cadence: daily[:label]), nil] unless result

      [Source.new(status: daily[:stale].call(result.fetched_at, @now) ? :stale : :analyzed, computed_at: result.fetched_at, cadence: daily[:label]), result]
    end

    # Read when the page is opened: Redis only.
    def read_live
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = yield
      [Source.new(status: :analyzed, computed_at: @now, ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round), result]
    rescue StandardError => e
      Rails.logger.warn "type=supervision_overview.source_failed error=#{e.class}"
      [Source.new(status: :failed, message: e.is_a?(Supervision::Error) ? e.message : "analyse impossible (#{e.class})"), nil]
    end

    def read_snapshot(key)
      entry = @request ? Snapshot.fetch(key, now: @now) : Snapshot.read(key)
      source = Source.new(computed_at: entry.computed_at, ms: entry.ms, cadence: entry.cadence[:label], pending_since: entry.pending_since)

      if entry.failed?
        source.status = :failed
        source.message = entry.error
        [source, nil]
      elsif entry.result.nil?
        source.status = :missing
        source.message = entry.pending? ? 'calcul en cours' : 'aucun relevé, la tâche planifiée ne l’a pas encore calculé'
        [source, nil]
      else
        source.status = entry.stale?(@now) ? :stale : :analyzed
        [source, entry.result]
      end
    end

    # The issues of a source: what it says, or why it can not say anything.
    def source_issues(source, result, words)
      case source.status
      when :failed
        [issue(:warning, FAILED_LABEL, source.message)]
      when :missing
        [issue(:warning, MISSING_LABEL, source.message)]
      when :stale
        [issue(:warning, STALE_LABEL, "relevé du #{helpers.sv_time(source.computed_at)}, attendu #{source.cadence} : la tâche planifiée tourne-t-elle ?"), *send(words, result)]
      else
        send(words, result)
      end
    rescue StandardError => e
      Rails.logger.warn "type=supervision_overview.source_failed source=#{source.key} error=#{e.class}"
      source.status = :failed
      source.message = "analyse impossible (#{e.class})"
      [issue(:warning, FAILED_LABEL, source.message)]
    end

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
