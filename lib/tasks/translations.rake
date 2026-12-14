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
end
