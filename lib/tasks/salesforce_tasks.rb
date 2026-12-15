module SalesforceTasks
  # EN-8831 (merged on 2026-04-29) made every Compte_App__c upsert/update fail
  USERS_SYNC_BROKEN_SINCE = Date.new(2026, 4, 29)

  # Lead lookup, Contact lookup/upsert, Contact update, Compte_App__c upsert
  API_CALLS_PER_USER = 6

  OUTING_TABLE = 'Campaign'
  MEETING_LINK_FIELD = 'MeetingLink__c'

  # Catch-up: what was never synchronized (no salesforce_id) since CATCH_UP_SINCE, read from the
  # database and synchronized one record at a time, without Sidekiq (a lock left by a failed job
  # silently dropped the jobs of the same record).
  CATCH_UP_SINCE = Date.new(2026, 1, 1)
  CATCH_UP_STEPS = %w[outings users join_requests entreprise failures].freeze
  CATCH_UP_API_CALLS = { 'outings' => 4, 'users' => API_CALLS_PER_USER, 'join_requests' => 5, 'entreprise' => 4, 'failures' => 0 }.freeze
  CATCH_UP_MODELS = { 'outings' => 'Outing', 'users' => 'User', 'join_requests' => 'JoinRequest' }.freeze
  CATCH_UP_MIN_API_REQUESTS = 20_000
  CATCH_UP_CHECK_EVERY = 50
  CATCH_UP_PROGRESS_EVERY = 100
  # a cancelled, blacklisted or suspended outing gets no Campaign
  CATCH_UP_OUTING_STATUSES = %w[open closed full].freeze
  # SalesforceServices::Outing#is_synchable?: outings organized by the team or an ambassador
  CATCH_UP_ORGANIZER_PROFILES = %w[team ambassador].freeze

  class << self
    def users_to_resync since: USERS_SYNC_BROKEN_SINCE, after_id: nil
      users = User
        .joins(:address)
        .where(deleted: false)
        .where(salesforce_id: nil)
        .where('users.updated_at >= :since OR users.last_sign_in_at >= :since OR addresses.updated_at >= :since', since: since)

      users = users.where('users.id > ?', after_id) if after_id.present?
      users.order(:id)
    end

    # returns the ids of the users to resync (dry_run) or enqueued
    def resync_users since: USERS_SYNC_BROKEN_SINCE, after_id: nil, limit: nil, dry_run: true
      user_ids = users_to_resync(since: since, after_id: after_id).limit(limit).pluck(:id)

      return user_ids if dry_run

      user_ids.each do |user_id|
        SalesforceJob.perform_async('User', user_id, 'upsert')
      end
    end

    def daily_api_requests
      SalesforceServices::Connect.client.limits['DailyApiRequests']
    rescue StandardError
      nil
    end

    # EN-8689: online outings already linked to a Salesforce Campaign, with a meeting link
    def outings_with_meeting_link since:
      Outing
        .reorder(:id)
        .where(online: true)
        .where.not(salesforce_id: [nil, ''])
        .where.not(event_url: [nil, ''])
        .where("metadata->>'starts_at' >= ?", since.to_date.to_s)
    end

    # EN-8689: writes Campaign.MeetingLink__c only, for Campaigns whose value differs (idempotent).
    # Reads the database with a single pluck: no model saved, so no callback, notification or job.
    def backfill_meeting_links since:, dry_run: true, pause: 0.1
      client = SalesforceServices::Connect.client

      field = client.describe(OUTING_TABLE)['fields'].find { |f| f['name'] == MEETING_LINK_FIELD }
      raise "#{OUTING_TABLE}.#{MEETING_LINK_FIELD} not found in Salesforce" unless field
      raise "#{OUTING_TABLE}.#{MEETING_LINK_FIELD} is not updateable by the API user" unless field['updateable']

      max_length = field['length'].to_i
      rows = outings_with_meeting_link(since: since).pluck(:id, :salesforce_id, :event_url, :status)
      report = { statuses: rows.map(&:last).tally, updated: [], up_to_date: [], not_found: [], too_long: [], errors: [] }

      return report if rows.empty?

      # current values, keyed on the 15-char id (salesforce_id may be stored with 15 or 18 chars)
      ids = rows.map { |row| "'#{row[1]}'" }.uniq.join(',')
      current = client.query("SELECT Id, #{MEETING_LINK_FIELD} FROM #{OUTING_TABLE} WHERE Id IN (#{ids})").to_h do |record|
        [record['Id'][0, 15], record[MEETING_LINK_FIELD]]
      end

      rows.each do |outing_id, salesforce_id, event_url, _status|
        key = salesforce_id[0, 15]

        next report[:not_found] << outing_id unless current.key?(key)
        next report[:up_to_date] << outing_id if current[key] == event_url
        next report[:too_long] << outing_id if max_length.positive? && event_url.length > max_length

        unless dry_run
          begin
            client.update!(OUTING_TABLE, { Id: salesforce_id, MEETING_LINK_FIELD => event_url })
            sleep pause
          rescue StandardError => e
            next report[:errors] << [outing_id, e.message]
          end
        end

        report[:updated] << [outing_id, current[key], event_url]
      end

      report
    end

    # outings with no Campaign, organized by the team or an ambassador, created or taking place since
    def catch_up_outings since: CATCH_UP_SINCE
      Outing.unscope(:order)
        .joins(:user)
        .where(users: { targeting_profile: CATCH_UP_ORGANIZER_PROFILES })
        .where(salesforce_id: [nil, ''], status: CATCH_UP_OUTING_STATUSES)
        .where("entourages.created_at >= :since OR entourages.metadata->>'starts_at' >= :day", since: since, day: since.to_date.to_s)
        .order(:id)
    end

    # validated users with an address and no Compte_App__c, active since
    def catch_up_users since: CATCH_UP_SINCE
      users_to_resync(since: since).where(validation_status: 'validated')
    end

    # accepted registrations with no CampaignMember, of active accounts, to the outings above
    def catch_up_join_requests since: CATCH_UP_SINCE
      JoinRequest
        .joins("JOIN entourages ON entourages.id = join_requests.joinable_id AND join_requests.joinable_type = 'Entourage'")
        .joins('JOIN users organizers ON organizers.id = entourages.user_id')
        .joins(:user)
        .where(entourages: { group_type: 'outing', status: CATCH_UP_OUTING_STATUSES })
        .where(organizers: { targeting_profile: CATCH_UP_ORGANIZER_PROFILES })
        .where(salesforce_id: nil, status: JoinRequest::ACCEPTED_STATUS)
        .where(users: { deleted: false })
        .where("join_requests.created_at >= :since OR entourages.metadata->>'starts_at' >= :day", since: since, day: since.to_date.to_s)
        .order('join_requests.id')
    end

    # users registered to a company event (sf_campaign_id), created or updated since
    def catch_up_entreprise_users since: CATCH_UP_SINCE
      User.where(deleted: false)
        .where("users.options->>'sf_campaign_id' <> ''")
        .where('users.created_at >= :since OR users.updated_at >= :since', since: since)
        .order(:id)
    end

    def catch_up_scope step, since:
      case step
      when 'outings' then catch_up_outings(since: since)
      when 'users' then catch_up_users(since: since)
      when 'join_requests' then catch_up_join_requests(since: since)
      when 'entreprise' then catch_up_entreprise_users(since: since)
      else raise ArgumentError, "unknown step #{step}"
      end
    end

    # Synchronizes the steps in order (an outing's Campaign before its registrations), and stops
    # when fewer than min_api_requests daily Salesforce API requests remain. Idempotent: what
    # was synchronized gets a salesforce_id and is not selected again, so it can be run again.
    # Dry run by default: counts only.
    def catch_up since: CATCH_UP_SINCE, steps: CATCH_UP_STEPS, limit: nil, dry_run: true, min_api_requests: CATCH_UP_MIN_API_REQUESTS, pause: 0, io: $stdout
      steps.map(&:to_s).index_with do |step|
        next catch_up_failures(dry_run: dry_run) if step == 'failures'

        ids = catch_up_scope(step, since: since).limit(limit).pluck(:id)
        next { candidates: ids.size, api_calls: ids.size * CATCH_UP_API_CALLS[step] } if dry_run

        catch_up_step(step, ids, min_api_requests: min_api_requests, pause: pause, io: io)
      end
    end

    def catch_up_step step, ids, min_api_requests:, pause:, io:
      result = { candidates: ids.size, synced: 0, skipped: 0, failed: Hash.new(0), stopped: false }

      ids.each_with_index do |id, index|
        if (index % CATCH_UP_CHECK_EVERY).zero? && api_requests_below?(min_api_requests)
          result[:stopped] = true
          break
        end

        outcome = catch_up_record(step, id)
        outcome.is_a?(Exception) ? result[:failed][outcome.class.name] += 1 : result[outcome] += 1

        io.puts "[#{step}] #{index + 1}/#{ids.size} synced=#{result[:synced]} skipped=#{result[:skipped]} failed=#{result[:failed].values.sum}" if ((index + 1) % CATCH_UP_PROGRESS_EVERY).zero?
        sleep pause if pause.positive?
      end

      result
    end

    # :synced, :skipped (nothing to send, synchronized meanwhile...) or the error
    def catch_up_record step, id
      return catch_up_entreprise_user(id) if step == 'entreprise'

      record = CATCH_UP_MODELS.fetch(step).constantize.unscoped.find_by(id: id)
      # gone, or synchronized meanwhile (an outing's Campaign brings its registrations)
      return :skipped if record.nil? || record.salesforce_id.present?

      salesforce_id = record.sf.upsert
      resolve_sync_failure(record)

      salesforce_id ? :synced : :skipped
    rescue StandardError => e
      SalesforceSyncFailure.record!(record.class.name, record.id, 'upsert', e) if record
      e
    end

    def catch_up_entreprise_user id
      return :skipped unless user = User.find_by(id: id)

      # nil: already a member of the campaign, or nothing to send
      SyncSfEntrepriseParticipantJob.new.perform(user.sf_campaign_id, user.id) ? :synced : :skipped
    rescue StandardError => e
      e
    end

    # outings' failures may be recorded as Entourage
    def resolve_sync_failure record
      types = record.is_a?(Entourage) ? %w[Entourage Outing] : [record.class.name]
      types.each { |type| SalesforceSyncFailure.resolve(type, record.id) }
    end

    # failures that no longer mean anything: the record is gone, was synchronized since, or is
    # a registration of a deleted account (no longer synchronized)
    def catch_up_failures dry_run: true
      obsolete = SalesforceSyncFailure.all.select { |failure| obsolete_sync_failure?(failure) }
      SalesforceSyncFailure.where(id: obsolete.map(&:id)).delete_all unless dry_run

      { obsolete: obsolete.size, by_type: obsolete.map(&:record_type).tally }
    end

    def obsolete_sync_failure? failure
      return false unless model = failure.record_type.safe_constantize
      return true unless record = model.unscoped.find_by(id: failure.record_id)
      return true if failure.verb == 'upsert' && record.try(:salesforce_id).present?

      record.is_a?(JoinRequest) && !!record.user&.deleted?
    end

    def api_requests_below? min_api_requests
      return false unless api_requests = daily_api_requests

      api_requests['Remaining'].to_i < min_api_requests
    end
  end
end
