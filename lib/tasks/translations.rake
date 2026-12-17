namespace :translations do
  desc 'Estimate the cost of Google Cloud Translation from the volume of translatable texts: READ ONLY, aggregates only. MONTHS=3 (complete months before the current one)'
  task cost_estimate: :environment do
    result = TranslationServices::CostEstimate.call(months: ENV.fetch('MONTHS', 3).to_i)
    number = ->(value) { value.to_i.to_s.reverse.scan(/\d{1,3}/).join(' ').reverse }

    result[:months].each do |month|
      puts "== #{month.month.strftime('%Y-%m')}"
      month.lines.sort_by { |line| -line.billed }.each do |line|
        puts format('  %-42s %-14s %9s textes %12s car. %14s facturés', line.source, line.kind, number.(line.records), number.(line.characters), number.(line.billed))
      end
    end

    result[:months].each do |month|
      puts "== #{month.month.strftime('%Y-%m')} : conversations privées de langues différentes (traduites vers la langue des autres participants)"
      month.private_lines.sort_by { |line| -line.billed }.each do |line|
        puts format('  %-42s %-14s %9s textes %12s car. %14s facturés', line.source, line.kind, number.(line.records), number.(line.characters), number.(line.billed))
      end
      puts format('  %-42s %-14s %9s (texte, langue) %6s car. %9s facturés', 'diffusions, une fois par langue', 'broadcast', number.(month.broadcasts.records), number.(month.broadcasts.characters), number.(month.broadcasts.billed))
    end

    puts '== Traductions réécrites après leur création (proxy des modifications)'
    result[:edits].each { |type, counts| puts format('  %-12s %8s traductions, %8s réécrites', type, number.(counts[:total]), number.(counts[:edited])) }

    puts '== Langues des utilisateurs connectés depuis 90 jours'
    result[:user_languages].each { |lang, users| puts format('  %-6s %8s', lang, number.(users)) }

    puts "== Scénarios (moyenne mensuelle, 500 000 car. gratuits par mois, #{TranslationServices::CostEstimate::PRICE_PER_MILLION} USD / million ensuite)"
    result[:scenarios].each do |name, scenario|
      puts format('  %-110s %14s car./mois  %8.2f USD/mois', name, number.(scenario[:average_monthly_billed]), scenario[:average_monthly_cost])
    end
  end

  desc 'Estimate the cost of translating the history that has no translation: READ ONLY, aggregates only. MONTHS=12 (the current month included)'
  task backfill_estimate: :environment do
    result = TranslationServices::BackfillEstimate.call(months: ENV.fetch('MONTHS', 12).to_i)
    number = ->(value) { value.to_i.to_s.reverse.scan(/\d{1,3}/).join(' ').reverse }

    puts 'Une traduction manque quand la ligne n’existe pas ou que le champ est vide dans une langue cible (règles actuelles).'
    result[:months].each do |month|
      puts format('== %s : %s textes, %s incomplets (%s %%), %s car. à envoyer', month.month.strftime('%Y-%m'), number.(month.records), number.(month.incomplete),
                  month.records.zero? ? '-' : (month.incomplete * 100.0 / month.records).round, number.(month.billed))
      month.lines.sort_by { |line| -line.billed }.each do |line|
        puts format('  %-58s %9s textes %9s incomplets %14s car.', line.source, number.(line.records), number.(line.incomplete), number.(line.billed))
      end
    end

    puts "== Rattrapage des N derniers mois (#{TranslationServices::CostEstimate::PRICE_PER_MILLION} USD / million de caractères, 500 000 gratuits une fois)"
    result[:cumulative].each do |months, total|
      puts format('  %3d mois : %14s car. %10.2f USD', months, number.(total[:billed]), total[:cost])
    end
  end

  # rake translations:backfill FROM=2026-12-01                                  (à blanc)
  # rake translations:backfill FROM=2026-12-01 DRY_RUN=false MAX_CHARS=1200000  (traduit)
  desc 'Translate the history that has no translation, the most recent first, without notifying it. DRY RUN unless DRY_RUN=false. ' \
       'FROM=2026-12-01 (required), TO= (at most 1 day ago, the default), MAX_CHARS=1000000 (characters sent), THREADS=4'
  task backfill: :environment do
    parse = lambda do |name|
      Time.zone.parse(ENV[name].to_s) or abort("#{name}=AAAA-MM-JJ invalide : #{ENV[name].inspect}")
    rescue ArgumentError
      abort("#{name}=AAAA-MM-JJ invalide : #{ENV[name].inspect}")
    end

    abort('FROM=AAAA-MM-JJ est obligatoire, ex. : rake translations:backfill FROM=2026-12-01') if ENV['FROM'].blank?

    backfill = TranslationServices::Backfill.new(
      from: parse.('FROM'),
      to: (parse.('TO') if ENV['TO'].present?),
      max_characters: Integer(ENV.fetch('MAX_CHARS', TranslationServices::Backfill::DEFAULT_MAX_CHARACTERS)),
      threads: Integer(ENV.fetch('THREADS', TranslationServices::Backfill::DEFAULT_THREADS))
    )

    if ENV['DRY_RUN'] == 'false'
      # the translations run in threads: everything is loaded before they start
      Rails.application.eager_load!
      backfill.call
    else
      backfill.dry_run
    end
  end
end
