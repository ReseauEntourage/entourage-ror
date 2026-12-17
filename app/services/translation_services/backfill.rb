module TranslationServices
  # Translates the history whose translation is missing (TranslationServices::Backlog), the most recent texts first, up
  # to a number of characters sent: `rake translations:backfill` (a dry run unless DRY_RUN=false).
  #
  # NO NOTIFICATION. The push notification of a chat message or of an action is triggered by the creation of its
  # Translation row (PushNotificationTriggerObserver): creating the row of an old text would notify it months later.
  # The backfill disables that observer for Translation, in its own process only and while it runs; it is restored
  # only once no translation is running any more. For the same reason:
  #   - the texts of the last day are left to TranslatorJob (it may still be running, or be retried for an hour);
  #   - it never goes through Sidekiq: the workers would notify.
  #
  # It can be run again: what is translated is not sent again (Translatable#translate! sends only the missing
  # languages). It stops on a failure of the service that lasts (the quota of the day, a refused key), when the
  # characters sent reach the cap, and on Ctrl-C or SIGTERM; what was translated before is kept.
  class Backfill
    MIN_AGE = 1.day
    DEFAULT_MAX_CHARACTERS = 1_000_000
    DEFAULT_THREADS = 4
    ATTEMPTS = 3
    # the quota per minute resets within a minute
    QUOTA_DELAY = 60
    PROGRESS_EVERY = 60
    OUTCOMES = { translated: 'traduits', resume: 'à reprendre', error: 'en erreur', gone: 'supprimés depuis' }.freeze

    attr_reader :from, :to

    # @param to [Time, nil] at most MIN_AGE ago (the default)
    # @param max_characters [Integer] the cap of characters sent (billed) in this run; the texts being translated when
    #   it is reached are finished
    def initialize(from:, to: nil, max_characters: DEFAULT_MAX_CHARACTERS, threads: DEFAULT_THREADS, output: $stdout)
      @from = from
      @to = [to || MIN_AGE.ago, MIN_AGE.ago].min
      @max_characters = max_characters
      @threads = threads
      @output = output
      @lock = Mutex.new
      @stats = Hash.new(0)
      @sent = Concurrent::AtomicFixnum.new(0)
      @stop = nil
    end

    # What would be sent, and how far the cap goes. Sends nothing, writes nothing.
    # @return [Array<Backlog::Row>]
    def dry_run
      rows = backlog.rows
      report(rows)
      log('À blanc : rien n’a été envoyé. Pour traduire : DRY_RUN=false.')
      rows
    end

    # @return [Hash] the count of each outcome (OUTCOMES), sent: the characters billed, stop: why it stopped before the
    #   end (nil when everything was done)
    def call
      rows = backlog.rows
      report(rows)

      if rows.any?
        return refuse('DISABLE_TRANSLATIONS_ON_WRITE est actif : rien ne serait traduit.') if Translation.disable_on_write?
        return refuse('GOOGLE_TRANSLATE_API_KEY absente : rien ne serait traduit.') unless GoogleClient.configured?

        translate_all(rows)
      end

      result
    end

    private

    def backlog
      Backlog.new(from: @from, to: @to)
    end

    def translate_all rows
      queue = Queue.new
      rows.each { |row| queue << row }
      started = Time.current
      log(format('%s  début : %s textes, %d fils, plafond %s car.', started.strftime('%H:%M'), number(rows.size), @threads, number(@max_characters)))

      counting do
        Translation.observers.disable(PushNotificationTriggerObserver) do
          workers = Array.new(@threads) { Thread.new { work(queue) } }

          begin
            wait(workers, rows.size, started)
          rescue SignalException => e
            stop!("interrompu (#{e.signm})")
            log('Arrêt demandé : les traductions en cours se terminent…')
          ensure
            stop!('arrêt') if workers.any?(&:alive?)
            finish(workers)
          end
        end
      end

      log(summary(started))
    end

    # the characters of the requests that succeed: those billed
    def counting
      subscription = ActiveSupport::Notifications.subscribe(GoogleClient::INSTRUMENTATION) do |event|
        @sent.increment(event.payload[:characters]) unless event.payload[:exception]
      end

      yield
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription) if subscription
    end

    def work queue
      until stopped?
        row = begin
          queue.pop(true)
        rescue ThreadError
          break
        end

        outcome = Rails.application.executor.wrap { translate(row) }
        @lock.synchronize { @stats[outcome] += 1 }
        stop!("plafond de #{number(@max_characters)} car. atteint : relancer pour continuer") if @sent.value >= @max_characters
      end
    rescue StandardError => e
      stop!("erreur inattendue : #{e.class}")
    end

    def translate row
      record = row.klass.constantize.unscoped.find_by(id: row.id)
      return :gone unless record

      attempts = 0
      begin
        record.translate!
        :translated
      rescue GoogleClient::RequestFailed => e
        # what was translated before the failure is saved: a new attempt, or the next run, sends only the rest
        attempts += 1
        if e.retryable? && attempts < ATTEMPTS && !stopped?
          sleep(e.status == 429 ? QUOTA_DELAY : 10 * attempts)
          retry
        end

        stop!("Cloud Translation : #{e.message}")
        :resume
      rescue StandardError => e
        log("  #{row.klass} #{row.id} : #{e.class}")
        :error
      end
    end

    def wait workers, total, started
      last = Time.current

      ActiveSupport::Dependencies.interlock.permit_concurrent_loads do
        while (alive = workers.find(&:alive?))
          alive.join(10)
          next if Time.current - last < PROGRESS_EVERY

          last = Time.current
          log(progress(total, started))
        end
      end
    end

    # The observer is restored once this returns: no translation may be running any more. A second signal stops them
    # where they are (the process is the only one where the observer is disabled).
    def finish workers
      workers.each(&:join)
    rescue SignalException
      workers.each(&:kill).each(&:join)
    end

    def report rows
      log(format('Traductions manquantes des textes créés du %s au %s (langues : %s), les plus récents d’abord',
                 @from.strftime('%Y-%m-%d %H:%M'), @to.strftime('%Y-%m-%d %H:%M'), Translation::LANGUAGES.join(', ')))

      rows.group_by { |row| row.created_at.strftime('%Y-%m') }.sort.each do |month, in_month|
        log(format('%s : %s textes, %s car.', month, number(in_month.size), number(in_month.sum(&:billed))))
        in_month.group_by(&:source).sort.each do |source, texts|
          log(format('    %-56s %9s textes %13s car.', source, number(texts.size), number(texts.sum(&:billed))))
        end
      end

      billed = rows.sum(&:billed)
      log(format('Total : %s textes, %s car. à envoyer, ~%.0f USD (%d USD le million, avant les %s car. gratuits du mois)',
                 number(rows.size), number(billed), billed * CostEstimate::PRICE_PER_MILLION / 1_000_000.0,
                 CostEstimate::PRICE_PER_MILLION, number(CostEstimate::FREE_CHARACTERS_PER_MONTH)))
      log(cap(rows)) if billed > @max_characters
    end

    # how far the cap goes, the most recent texts first
    def cap rows
      total = 0
      covered = rows.take_while { |row| (total += row.billed) <= @max_characters }
      reached = covered.last ? "jusqu’aux textes du #{covered.last.created_at.strftime('%Y-%m-%d %H:%M')}" : 'aucun texte'

      format('Plafond de %s car. : environ %s textes sur %s, %s. Relancer ensuite pour la suite, ou augmenter MAX_CHARS.',
             number(@max_characters), number(covered.size), number(rows.size), reached)
    end

    def progress total, started
      done = @lock.synchronize { @stats.values.sum }
      left = done.zero? ? '?' : ((total - done) * (Time.current - started) / done / 60).ceil

      format('%s  %s / %s textes, %s car. envoyés, reste ~%s min', Time.current.strftime('%H:%M'), number(done), number(total), number(@sent.value), left)
    end

    def summary started
      outcomes = OUTCOMES.filter_map { |outcome, label| "#{label} #{number(@stats[outcome])}" if @stats[outcome].positive? }
      lines = [format('Fin : %s ; %s car. envoyés (~%.2f USD) en %d min.', outcomes.join(', ').presence || 'rien', number(@sent.value),
                      @sent.value * CostEstimate::PRICE_PER_MILLION / 1_000_000.0, ((Time.current - started) / 60).round)]
      lines << "Arrêt : #{@stop}" if @stop
      lines.join("\n")
    end

    def result
      OUTCOMES.keys.to_h { |outcome| [outcome, @stats[outcome]] }.merge(sent: @sent.value, stop: @stop)
    end

    def refuse message
      log(message)
      stop!(message)
      result
    end

    def stop! reason
      @lock.synchronize { @stop ||= reason }
    end

    def stopped?
      @lock.synchronize { @stop }
    end

    def log message
      @output.puts(message)
    end

    def number value
      value.to_i.to_s.reverse.scan(/\d{1,3}/).join(' ').reverse
    end
  end
end
