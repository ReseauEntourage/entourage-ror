# Read-only summary of what Mailjet did with the emails sent by the platform,
# for the super admin dashboard (Admin::SuperAdminController#emails).
#
# The app only knows that an email was handed over to Mailjet (EmailDelivery);
# whether Mailjet really sent it or blocked it (template error, bounce...) is
# only known by Mailjet. This service reads it from the Mailjet REST API.
#
# One row per campaign (the X-Mailjet-Campaign header, i.e. the campaign_name
# given to MailjetMailer#mailjet_email). Newsletters and marketing workflows
# managed in Mailjet (campaign names "mj.nl=..." and "wf...") are left out:
# they weigh tens of thousands of messages, and are not sent by the platform.
class MailjetDashboardService
  class Error < StandardError; end

  API_URL = 'https://api.mailjet.com/v3/REST'.freeze
  PAGE_SIZE = 1000
  # A campaign is read up to this many pages (most recent messages first);
  # beyond that its row is flagged as truncated (counts are then lower bounds).
  MAX_PAGES_PER_CAMPAIGN = 5
  # A page of 1000 messages takes up to ~8s: requests are made in parallel.
  THREADS = 6
  CACHE_TTL = 10.minutes

  # Mailjet message statuses
  FAILED_STATUSES = %w(blocked bounce hardbounced softbounced).freeze
  PENDING_STATUSES = %w(queued deferred unknown).freeze
  # a run = messages of a campaign sent within this delay of its latest message
  RUN_WINDOW = 1.hour

  MARKETING_NAME = /\A(mj\.nl=|wf\d+)/.freeze

  Row = Struct.new(
    :name, :total, :delivered, :failed, :pending, :last_sent_at,
    :last_run_total, :last_run_failed, :last_failure_at, :last_failure_id, :last_failure_reason,
    :truncated,
    keyword_init: true
  ) do
    # :ok, :warning (some messages of the last run failed) or :error (most of them)
    def state
      return :ok if last_run_failed.zero?

      last_run_failed * 2 >= last_run_total ? :error : :warning
    end
  end

  Result = Struct.new(:rows, :truncated, :since, :fetched_at, keyword_init: true)

  def self.call(days: 3, refresh: false)
    key = "mailjet_dashboard:v2:#{days}"
    Rails.cache.delete(key) if refresh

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
    messages = fetch_messages(campaigns.keys, since)

    rows = campaigns.filter_map do |id, name|
      build_row(name, messages.fetch(id)) if messages.fetch(id)[:data].any?
    end
    add_failure_reasons(rows)

    Result.new(
      rows: rows.sort_by { |row| [-state_rank(row.state), row.name] },
      truncated: rows.any?(&:truncated),
      since: since,
      fetched_at: Time.zone.now
    )
  end

  private

  # { campaign id => campaign name }, platform campaigns only
  def fetch_campaigns
    get('campaign', IsDeleted: false, Limit: PAGE_SIZE)['Data']
      .reject { |campaign| self.class.marketing?(campaign['CustomValue']) }
      .to_h { |campaign| [campaign['ID'], campaign['CustomValue'].presence || "campagne ##{campaign['ID']}"] }
  end

  # { campaign id => { data: [messages, most recent first], truncated: bool } }
  #
  # First page of every campaign, then the following pages (up to
  # MAX_PAGES_PER_CAMPAIGN) of those whose first page was full, all at once.
  def fetch_messages(campaign_ids, since)
    first_pages = parallel_map(campaign_ids) { |id| fetch_page(id, since, 0) }
    messages = campaign_ids.zip(first_pages).to_h { |id, page| [id, { data: page, truncated: false }] }

    next_pages = messages.select { |_, m| m[:data].size == PAGE_SIZE }.keys.product((1...MAX_PAGES_PER_CAMPAIGN).to_a)
    results = parallel_map(next_pages) { |id, page| fetch_page(id, since, page) }

    next_pages.zip(results).each do |(id, _), page|
      messages[id][:data] += page
      messages[id][:truncated] = true if page.size == PAGE_SIZE
    end

    messages
  end

  def fetch_page(campaign_id, since, page)
    get('message', CampaignID: campaign_id, FromTS: since.iso8601, Limit: PAGE_SIZE,
                   Offset: page * PAGE_SIZE, Sort: 'ArrivedAt DESC')['Data']
  end

  def build_row(name, campaign_messages)
    messages = campaign_messages[:data]
      .map { |message| message.merge('At' => Time.zone.parse(message['ArrivedAt'])) }
      .sort_by { |message| message['At'] }
    last_at = messages.last['At']
    run = messages.select { |message| message['At'] >= last_at - RUN_WINDOW }
    failures = messages.select { |message| failed?(message) }
    pending = messages.count { |message| PENDING_STATUSES.include?(message['Status']) }
    last_failure = failures.last

    Row.new(
      name: name,
      total: messages.size,
      delivered: messages.size - failures.size - pending,
      failed: failures.size,
      pending: pending,
      last_sent_at: last_at,
      last_run_total: run.size,
      last_run_failed: run.count { |message| failed?(message) },
      last_failure_at: last_failure && last_failure['At'],
      last_failure_id: last_failure && last_failure['ID'],
      truncated: campaign_messages[:truncated]
    )
  end

  def failed?(message)
    FAILED_STATUSES.include?(message['Status'])
  end

  def state_rank(state)
    { error: 2, warning: 1, ok: 0 }.fetch(state)
  end

  # The reason of the last failure of each campaign, read from Mailjet.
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
  # An item that is an array is passed to the block as separate arguments.
  def parallel_map(items)
    queue = Queue.new
    items.each_with_index { |item, index| queue << [item, index] }
    results = Array.new(items.size)
    error = nil

    Array.new([THREADS, items.size].min) do
      Thread.new do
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
    end.each(&:join)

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
