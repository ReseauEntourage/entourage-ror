# Read-only summary of what Mailjet did with the emails sent by the platform,
# for the super admin dashboard (Admin::SuperAdminController#emails).
#
# The app only knows that an email was handed over to Mailjet (EmailDelivery);
# whether Mailjet really sent it or blocked it (template error, bounce...) is
# only known by Mailjet. This service reads it from the Mailjet REST API.
#
# One row per campaign (the X-Mailjet-Campaign header, i.e. the campaign_name
# given to MailjetMailer#mailjet_email), analysed on its MESSAGES_PER_CAMPAIGN
# most recent messages: enough to tell whether the last runs went well, and
# cheap (one request per campaign).
#
# Only the campaigns of the registry (MailCampaigns) are tracked: a row for each of
# them, even one that never sent anything, flagged "silent" when it has sent nothing for
# longer than its expected rhythm. The retired campaigns are ignored, and a campaign that
# is in neither list is a row of its own (`unregistered`) as long as it has sent something
# in the last UNREGISTERED_WINDOW. The result is kept in Redis for a day (shared
# by the web dynos and by the daily task that recomputes it, see
# lib/tasks/mailjet_dashboard.rake). Newsletters and marketing workflows managed
# in Mailjet (campaign names "mj.nl=..." and "wf...") are left out: they are not
# sent by the platform.
class MailjetDashboardService
  class Error < StandardError; end

  API_URL = 'https://api.mailjet.com/v3/REST'.freeze
  MESSAGES_PER_CAMPAIGN = 100
  # Requests are made in parallel, a few at a time.
  THREADS = 6
  # The snapshot is recomputed when older than CACHE_TTL; it stays in Redis twice
  # as long, so that a late daily task does not leave the page empty.
  CACHE_TTL = 1.day
  CACHE_KEY = 'mailjet_dashboard:snapshot:v3'.freeze
  # a campaign of no registry is listed only when it sent something within this delay
  UNREGISTERED_WINDOW = 30.days
  # a run = the messages of a campaign sent within this delay of its latest message
  RUN_WINDOW = 1.hour

  # Mailjet message statuses
  FAILED_STATUSES = %w(blocked bounce hardbounced softbounced).freeze
  PENDING_STATUSES = %w(queued deferred unknown).freeze

  # Mailjet message states (GET /messagestate) that the platform can fix: the
  # message was refused because of its template, not because of its recipient.
  # Only these make a campaign "failing": the other blocks and bounces (unknown
  # or full mailbox, typo in the domain, address already blocked or reported as
  # spam...) happen every week for a few addresses and would keep every
  # campaign in a permanent warning, hiding the real problems.
  TEMPLATE_STATE_IDS = [
    17, # bad or empty template
    18  # error in template language
  ].freeze

  MARKETING_NAME = /\A(mj\.nl=|wf\d+)/.freeze

  # silent: nothing sent for longer than silence_after (seconds), the expected rhythm of the
  # campaign, computed when the snapshot is made. unregistered: not in MailCampaigns.
  Row = Struct.new(
    :name, :total, :delivered, :failed, :rejected, :pending, :last_sent_at,
    :last_run_total, :last_run_failed, :last_failure_at, :last_failure_id, :last_failure_reason,
    :silent, :silence_after, :unregistered,
    keyword_init: true
  ) do
    # :error (most of the last run failed), :silent (nothing sent for too long), :warning
    # (some messages of the last run failed) or :ok
    def state
      failure = failure_state
      return failure unless failure == :ok

      silent ? :silent : :ok
    end

    def failure_state
      return :ok if last_run_failed.to_i.zero?

      last_run_failed * 2 >= last_run_total ? :error : :warning
    end
  end

  TIME_ATTRIBUTES = %i(last_sent_at last_failure_at).freeze

  Result = Struct.new(:rows, :fetched_at, keyword_init: true) do
    def to_json(*)
      { fetched_at: fetched_at, rows: rows.map(&:to_h) }.to_json
    end

    def self.from_json(json)
      data = JSON.parse(json)

      new(
        fetched_at: Time.zone.parse(data.fetch('fetched_at')),
        rows: data.fetch('rows').map do |attributes|
          TIME_ATTRIBUTES.each { |name| attributes[name.to_s] &&= Time.zone.parse(attributes[name.to_s]) }
          Row.new(**attributes.symbolize_keys)
        end
      )
    end
  end

  # The snapshot of the last computation, recomputed (and stored) when missing,
  # older than CACHE_TTL, or when a refresh is requested.
  def self.call(refresh: false)
    snapshot = refresh ? nil : read_snapshot
    return snapshot if snapshot && snapshot.fetched_at > CACHE_TTL.ago

    new.call.tap do |result|
      write_snapshot(result)
      Supervision::History.record(:emails, result)
    end
  end

  def self.read_snapshot
    json = $redis.get(CACHE_KEY)
    json && Result.from_json(json)
  rescue Redis::BaseError, JSON::ParserError, ArgumentError => e
    Rails.logger.warn "type=mailjet_dashboard.read_snapshot_failed error=#{e.class}"
    nil
  end

  def self.write_snapshot(result)
    $redis.set(CACHE_KEY, result.to_json, ex: (CACHE_TTL * 2).to_i)
  rescue Redis::BaseError => e
    Rails.logger.warn "type=mailjet_dashboard.write_snapshot_failed error=#{e.class}"
  end

  def self.marketing?(name)
    name.to_s.match?(MARKETING_NAME)
  end

  def call
    now = Time.zone.now
    campaigns = fetch_campaigns
    messages = parallel_map(campaigns.keys) { |id| fetch_messages(id) }

    # a campaign can exist several times in Mailjet under the same name
    messages_by_name = campaigns.values.zip(messages).group_by(&:first).transform_values do |pairs|
      pairs.flat_map(&:last).sort_by { |message| message['At'] }
    end
    # a tracked campaign has a row even when Mailjet has never heard of it
    MailCampaigns.active.each { |campaign| messages_by_name[campaign.name] ||= [] }

    rows = messages_by_name.filter_map { |name, campaign_messages| build_row(name, campaign_messages, now) }
    add_failure_reasons(rows)

    Result.new(rows: rows.sort_by { |row| [-state_rank(row.state), row.name] }, fetched_at: now)
  end

  private

  # { campaign id => campaign name }, platform campaigns only, without the retired ones
  def fetch_campaigns
    get('campaign', IsDeleted: false, Limit: 1000)['Data']
      .reject { |campaign| self.class.marketing?(campaign['CustomValue']) }
      .reject { |campaign| MailCampaigns.retired?(campaign['CustomValue']) }
      .to_h { |campaign| [campaign['ID'], campaign['CustomValue'].presence || "campagne ##{campaign['ID']}"] }
  end

  def fetch_messages(campaign_id)
    get('message', CampaignID: campaign_id, Limit: MESSAGES_PER_CAMPAIGN, Sort: 'ArrivedAt DESC')['Data']
      .map { |message| message.merge('At' => Time.zone.parse(message['ArrivedAt'])) }
      .sort_by { |message| message['At'] }
  end

  def build_row(name, messages, now)
    campaign = MailCampaigns.find(name)
    return if messages.empty? && campaign.nil?
    return silent_row(campaign, now) if messages.empty?

    last_at = messages.last['At']
    return if campaign.nil? && last_at < now - UNREGISTERED_WINDOW

    run = messages.select { |message| message['At'] >= last_at - RUN_WINDOW }
    failures = messages.select { |message| failed?(message) }
    rejected = messages.count { |message| rejected?(message) }
    pending = messages.count { |message| PENDING_STATUSES.include?(message['Status']) }
    last_failure = failures.last

    Row.new(
      name: name,
      total: messages.size,
      delivered: messages.size - failures.size - rejected - pending,
      failed: failures.size,
      rejected: rejected,
      pending: pending,
      last_sent_at: last_at,
      last_run_total: run.size,
      last_run_failed: run.count { |message| failed?(message) },
      last_failure_at: last_failure && last_failure['At'],
      last_failure_id: last_failure && last_failure['ID'],
      silent: silent?(campaign, last_at, now),
      silence_after: campaign&.silence_after&.to_i,
      unregistered: campaign.nil?
    )
  end

  # a tracked campaign that Mailjet has no message of
  def silent_row(campaign, now)
    Row.new(
      name: campaign.name, total: 0, delivered: 0, failed: 0, rejected: 0, pending: 0, last_sent_at: nil,
      last_run_total: 0, last_run_failed: 0,
      silent: silent?(campaign, nil, now), silence_after: campaign.silence_after&.to_i, unregistered: false
    )
  end

  def silent?(campaign, last_sent_at, now)
    return false unless campaign&.silence_after

    last_sent_at.nil? || last_sent_at < now - campaign.silence_after
  end

  # blocked because of the template
  def failed?(message)
    FAILED_STATUSES.include?(message['Status']) && TEMPLATE_STATE_IDS.include?(message['StateID'])
  end

  # blocked or bounced for a reason that does not depend on the platform
  def rejected?(message)
    FAILED_STATUSES.include?(message['Status']) && !failed?(message)
  end

  def state_rank(state)
    { error: 3, silent: 2, warning: 1, ok: 0 }.fetch(state)
  end

  # The reason Mailjet gives for the last failure of each campaign.
  def add_failure_reasons(rows)
    failing = rows.select(&:last_failure_id)
    reasons = parallel_map(failing) { |row| failure_reason(row.last_failure_id) }

    failing.zip(reasons).each { |row, reason| row.last_failure_reason = reason }
  end

  # "<state>: <explanation given by Mailjet>", e.g.
  #   error in template language: ... Variable or function not defined (outing.address)
  def failure_reason(message_id)
    event = get("messagehistory/#{message_id}")['Data'].find { |e| FAILED_STATUSES.include?(e['EventType']) }
    return unless event

    reason = event['Comment'].to_s.delete('\\').delete('"')
    reason = reason.sub(/\AText\/Plain : /, '').sub(/,?\s*Text\/HTML : .*\z/m, '')
    [event['State'], reason].map(&:presence).compact.join(': ').truncate(400)
  rescue Error => e
    "raison indisponible (#{e.message})"
  end

  # Same as items.map, but THREADS requests at a time (the first error is raised).
  def parallel_map(items)
    queue = Queue.new
    items.each_with_index { |item, index| queue << [item, index] }
    results = Array.new(items.size)
    error = nil

    threads = Array.new([THREADS, items.size].min) do
      Thread.new do
        Rails.application.executor.wrap do
          loop do
            item, index = queue.pop(true)
            results[index] = yield(item)
          rescue ThreadError
            break # queue empty
          rescue StandardError => e
            error ||= e
            break
          end
        end
      end
    end
    # the request thread waits for the others: let them autoload constants meanwhile
    ActiveSupport::Dependencies.interlock.permit_concurrent_loads { threads.each(&:join) }

    raise error if error

    results
  end

  def get(path, params = {})
    key = ENV['MAILJET_API_KEY']
    secret = ENV['MAILJET_SECRET_KEY']
    raise Error, 'MAILJET_API_KEY / MAILJET_SECRET_KEY manquantes' if key.blank? || secret.blank?

    uri = URI("#{API_URL}/#{path}")
    uri.query = params.to_query if params.any?

    request = Net::HTTP::Get.new(uri)
    request.basic_auth(key, secret)

    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 25) do |http|
      http.request(request)
    end

    raise Error, "Mailjet #{response.code}" unless response.is_a?(Net::HTTPSuccess)

    JSON.parse(response.body)
  rescue JSON::ParserError, SocketError, Timeout::Error, SystemCallError, OpenSSL::SSL::SSLError => e
    raise Error, e.class.to_s
  end
end
