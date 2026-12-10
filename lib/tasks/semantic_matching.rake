# Semantic matching of the entraides (local embedding model, pgvector). See docs/semantic_matching.md.
# The tasks that embed load the model (810 MB with Rails, 935 MB at its peak): run them in a one-off dyno
# (Heroku Scheduler) of at least 2.5 GB, never on a web dyno or a 512 MB worker.
namespace :semantic_matching do
  desc 'Fetch the local embedding model (from EMBEDDING_MODEL_BUCKET when set) and embed one text: checks that a dyno can run it'
  task download_model: :environment do
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    EmbeddingServices::Model.embed(['Laver mon linge'])

    puts "semantic_matching:download_model #{EmbeddingServices::Model.id} ready in #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).round(1)} s"
  end

  desc 'Upload the model files to the S3 bucket EMBEDDING_MODEL_BUCKET (prefix EMBEDDING_MODEL_PREFIX), from Hugging Face if not in the cache. Once per model, from a development machine'
  task publish_model: :environment do
    abort 'EMBEDDING_MODEL_BUCKET is not set' unless EmbeddingServices::ModelFiles.bucket_name

    keys = EmbeddingServices::ModelFiles.new.publish

    puts "semantic_matching:publish_model s3://#{EmbeddingServices::ModelFiles.bucket_name}/ #{keys.join(' ')}"
  end

  desc 'Compute the recommandations of the entraides that wait for it (Heroku Scheduler, hourly). LIMIT=500 MAX_MINUTES=45 RETRY_ERRORS=true'
  task process_pending: :environment do
    if ENV['RETRY_ERRORS'].to_s == 'true'
      OpenaiRequest.where(module_type: 'matching', status: 'error').update_all(status: OpenaiRequest::PENDING, updated_at: Time.current)
    end

    result = MatchingServices::PendingProcessor.new(
      limit: Integer(ENV.fetch('LIMIT', MatchingServices::PendingProcessor::DEFAULT_LIMIT)),
      max_runtime: Integer(ENV.fetch('MAX_MINUTES', 45)).minutes
    ).call

    puts "semantic_matching:process_pending #{result}"
  end

  desc 'Embed the open entraides of less than 30 days (before turning SEMANTIC_MATCHING_ENABLED on)'
  task backfill: :environment do
    scope = Entourage.unscoped
      .where(group_type: :action, status: %w[open full])
      .where('created_at >= ?', MatchingServices::Policy::MAX_OFFER_AGE.ago)

    store = EmbeddingServices::Store.new
    count = 0

    scope.find_in_batches(batch_size: 100) do |entraides|
      count += store.vectors_for(entraides).size
    end

    puts "semantic_matching:backfill embedded=#{count} model=#{EmbeddingServices::Model.id}"
  end

  desc 'Embed the events, groups, lieux solidaires and contents that a need can be answered with (before turning SEMANTIC_NEED_TYPES on). MAX_MINUTES=60'
  task backfill_catalog: :environment do
    catalog = EmbeddingServices::Catalog.new(max_runtime: Integer(ENV.fetch('MAX_MINUTES', 60)).minutes)
    EmbeddingServices::Model.warm_up

    result = catalog.call

    puts "semantic_matching:backfill_catalog #{result} model=#{EmbeddingServices::Model.id}"
  end

  desc 'Delete the embeddings that can no longer be used (Heroku Scheduler, daily)'
  task purge: :environment do
    deleted = EmbeddingServices::Purge.call

    puts "semantic_matching:purge #{deleted.map { |reason, count| "#{reason}=#{count}" }.join(' ')}"
  end

  desc 'Replay the labelled requests and candidates (offers, lieux, events, groups, contents) with the current model and thresholds (CALIBRATION=path to another set)'
  task calibrate: :environment do
    result = MatchingServices::Calibration.new(ENV['CALIBRATION'].presence || MatchingServices::Calibration::DEFAULT_PATH).call
    policy = MatchingServices::Policy

    puts "model=#{EmbeddingServices::Model.id} same_category_min=#{policy::SAME_CATEGORY_MIN} other_category_min=#{policy::OTHER_CATEGORY_MIN} bonus=#{policy::SAME_CATEGORY_BONUS}"
    puts "a right offer exists (#{result.requests}): #{result.right_offer_exists.to_h}"
    puts "no right offer (#{result.requests}): #{result.no_right_offer.to_h}"
    result.details.each do |detail|
      puts "- #{detail[:request]} → #{detail[:suggested] || '—'} (#{detail[:outcome]})#{" ; sans bonne offre : #{detail[:wrong_when_absent]}" if detail[:wrong_when_absent]}"
    end

    # a report per type, with the thresholds of the type
    result.types.each do |type, report|
      puts
      puts "#{type} same_category_min=#{policy.same_category_min(type)} other_category_min=#{policy.other_category_min(type)}"
      puts "a right one exists (#{report.requests}): #{report.right_exists.to_h}"
      puts "no right one (#{report.requests}): #{report.no_right.to_h}"
      report.details.each do |detail|
        puts "- #{detail[:request]} → #{detail[:suggested] || '—'} (#{detail[:outcome]})#{" ; sans bon candidat : #{detail[:wrong_when_absent]}" if detail[:wrong_when_absent]}"
      end
    end
  end

  desc 'Totals of the alerts about a new content by week and status, without any identifier (WEEKS=8)'
  task alerts_report: :environment do
    weeks = Integer(ENV.fetch('WEEKS', 8))
    rows = ContentAlert
      .where('created_at >= ?', weeks.weeks.ago.beginning_of_week)
      .group("date_trunc('week', created_at)", :kind, :status)
      .order(Arel.sql("date_trunc('week', created_at)"))
      .count

    puts "semantic_matching:alerts_report mode=#{ContentAlerts::Settings.mode}"
    rows.each { |(week, kind, status), count| puts "#{week.to_date} #{kind} #{status}=#{count}" }

    decided = ContentAlert.where('created_at >= ?', weeks.weeks.ago).where(status: %w[approved rejected sent]).group(:status).count
    validated = decided.values_at('approved', 'sent').compact.sum
    total = validated + decided.fetch('rejected', 0)
    puts "validation rate: #{total.positive? ? (100.0 * validated / total).round(1) : '-'} % (#{validated} validated, #{decided.fetch('rejected', 0)} rejected)"
  end
end
