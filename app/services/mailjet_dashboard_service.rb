# Read-only summary of what Mailjet did with the emails sent by the platform,
# for the super admin dashboard (Admin::SuperAdminController#emails).
#
# The app only knows that an email was handed over to Mailjet (EmailDelivery);
# whether Mailjet really sent it or blocked it (template error, bounce...) is
# only known by Mailjet. This service reads it from the Mailjet REST API.
#
# Counts come from the Mailjet counters (statcounters) of each campaign, which
# are exact and cheap, instead of reading the (many) messages; only the reason
# of the last failure is read from a message.
#
# One row per campaign (the X-Mailjet-Campaign header, i.e. the campaign_name
# given to MailjetMailer#mailjet_email). Newsletters and marketing workflows
# managed in Mailjet (campaign names "mj.nl=..." and "wf...") are left out:
# they weigh tens of thousands of messages, and are not sent by the platform.
class MailjetDashboardService
  class Error < StandardError; end

  API_URL = 'https://api.mailjet.com/v3/REST'.freeze
  # Requests are made in parallel, a few at a time.
  THREADS = 6
  CACHE_TTL = 10.minutes
  # a run = what a campaign sent within this delay of its latest activity
  RUN_WINDOW = 1.hour
  HOURLY_PERIOD = 2.days

  # Mailjet counters (statcounters) of the messages that failed, and their message status
  FAILURE_COUNTERS = {
    'MessageBlockedCount' => 'blocked',
    'MessageHardBouncedCount' => 'hardbounced',
    'MessageSoftBouncedCount' => 'softbounced'
  }.freeze
  FAILED_EVENTS = (FAILURE_COUNTERS.values + %w(bounce)).freeze
  PENDING_COUNTERS = %w(MessageQueuedCount MessageDeferredCount).freeze

  MARKETING_NAME = /\A(mj\.nl=|wf\d+)/.freeze

  Row = Struct.new(
    :name, :total, :delivered, :failed, :pending, :last_sent_at,
    :last_run_total, :last_run_failed, :last_failure_at, :last_failure_status, :last_failure_reason,
    keyword_init: true
  ) do
    # :ok, :warning (some messages of the last run failed) or :error (most of them)
    def state
      return :ok if last_run_failed.zero?

      last_run_failed * 2 >= last_run_total ? :error : :warning
    end
  end

  Result = Struct.new(:rows, :since, :fetched_at, keyword_init: true)

  def self.call(days: 3, refresh: false)
    key = "mailjet_dashboard:v3:#{days}"
    Rails.cache.delete(key) if refresh
    Rails.cache.delete('mailjet_dashboard:campaigns:v1') if refresh

    Rails.cache.fetch(key, expires_in: CACHE_TTL) { new(days: days).call }
  end

  def self.marketing?(name)
    name.to_s.match?(MARKETING_NAME)
  end

  def initialize(days: 3)
    @days = days
  end

  def call
    since = @days.days.ago.utc
    campaigns = fetch_campaigns
    counters = parallel_map(campaigns.keys) { |id| fetch_counters(id, since) }

    rows = campaigns.values.zip(counters).filter_map { |name, buckets| build_row(name, buckets) }
    add_last_failures(rows, campaigns.invert)

    Result.new(rows: rows.sort_by { |row| [-state_rank(row.state), row.name] }, since: since, fetched_at: Time.zone.now)
  end

  private

  # { campaign id => campaign name }, platform campaigns only. The list hardly
  # ever changes: it is kept longer than the rest.
  def fetch_campaigns
    Rails.cache.fetch('mailjet_dashboard:campaigns:v1', expires_in: 1.hour) do
      get('campaign', IsDeleted: false, Limit: 1000)['Data']
        .reject { |campaign| self.class.marketing?(campaign['CustomValue']) }
        .to_h { |campaign| [campaign['ID'], campaign['CustomValue'].presence || "campagne ##{campaign['ID']}"] }
    end
  end

  # Counters of a campaign: [daily buckets over the period, hourly buckets of the
  # last HOURLY_PERIOD], only those with some activity. Mailjet refuses hourly
  # counters over more than ~4 days.
  def fetch_counters(campaign_id, since)
    [fetch_buckets(campaign_id, 'Day', since), fetch_buckets(campaign_id, 'Hour', [since, HOURLY_PERIOD.ago.utc].max)]
  end

  def fetch_buckets(campaign_id, resolution, from)
    get('statcounters', CounterSource: 'Campaign', SourceId: campaign_id, CounterResolution: resolution,
                        CounterTiming: 'Message', FromTS: from.iso8601, ToTS: 1.hour.from_now.utc.iso8601,
                        Limit: 1000)['Data']
      .map { |bucket| bucket.merge('At' => Time.zone.parse(bucket['Timeslice'])) }
      .select { |bucket| bucket['Total'].to_i.positive? }
      .sort_by { |bucket| bucket['At'] }
  end

  # The last run is read from the hourly buckets, or from the last day when the
  # campaign did not send anything for HOURLY_PERIOD (weekly campaigns).
  def build_row(name, (days, hours))
    return if days.empty?

    last_at = (hours.presence || days).last['At']
    run = hours.any? ? hours.select { |bucket| bucket['At'] >= last_at - RUN_WINDOW } : [days.last]
    last_failure = (hours.presence || days).reverse.find { |bucket| failures(bucket).positive? }
    last_failure ||= days.reverse.find { |bucket| failures(bucket).positive? }

    Row.new(
      name: name,
      total: sum(days) { |bucket| bucket['Total'] },
      delivered: sum(days) { |bucket| bucket['MessageSentCount'] },
      failed: sum(days) { |bucket| failures(bucket) },
      pending: sum(days) { |bucket| PENDING_COUNTERS.sum { |counter| bucket[counter].to_i } },
      last_sent_at: last_at,
      last_run_total: sum(run) { |bucket| bucket['Total'] },
      last_run_failed: sum(run) { |bucket| failures(bucket) },
      last_failure_at: last_failure && last_failure['At'],
      last_failure_status: last_failure && FAILURE_COUNTERS.max_by { |counter, _| last_failure[counter].to_i }.last
    )
  end

  def failures(bucket)
    FAILURE_COUNTERS.keys.sum { |counter| bucket[counter].to_i }
  end

  def sum(buckets, &block)
    buckets.sum { |bucket| block.call(bucket).to_i }
  end

  def state_rank(state)
    { error: 2, warning: 1, ok: 0 }.fetch(state)
  end

  # The last failed message of each failing campaign, to give the reason Mailjet gives
  # (and the exact time of the failure).
  def add_last_failures(rows, ids_by_name)
    failing = rows.select(&:last_failure_status)

    parallel_map(failing) do |row|
      message = last_failed_message(ids_by_name.fetch(row.name), row.last_failure_status, row.last_failure_at)
      next unless message

      row.last_failure_at = Time.zone.parse(message['ArrivedAt'])
      row.last_failure_reason = failure_reason(message['ID'])
    end
  end

  def last_failed_message(campaign_id, status, from)
    get('message', CampaignID: campaign_id, MessageStatus: status, FromTS: from.utc.iso8601,
                   Limit: 1, Sort: 'ArrivedAt DESC')['Data'].first
  rescue Error
    nil
  end

  # "<state>: <explanation given by Mailjet>", e.g.
  #   error in template language: ... Variable or function not defined (outing.address)
  def failure_reason(message_id)
    event = get("messagehistory/#{message_id}")['Data'].find { |e| FAILED_EVENTS.include?(e['EventType']) }
    return unless event

    reason = event['Comment'].to_s.delete('\\').delete('"')
    reason = reason.sub(/\AText\/Plain : /, '').sub(/,?\s*Text\/HTML : .*\z/m, '')
    [event['State'], reason].map(&:presence).compact.join(': ').truncate(400)
  rescue Error => e
    "raison indisponible (#{e.message})"
  end

  # Same as items.map, but THREADS requests at a time (the first error is raised).
  # An item that is an array is passed to the block as separate arguments.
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
            results[index] = item.is_a?(Array) ? yield(*item) : yield(item)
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
