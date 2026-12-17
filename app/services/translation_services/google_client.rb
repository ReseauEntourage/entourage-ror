module TranslationServices
  # Google Cloud Translation, Basic edition (v2), by its REST API.
  # https://cloud.google.com/translate/docs/reference/rest/v2/translate
  #
  # Replaces the scraping of translate.google.com, which now asks for a captcha. Billed by the character sent
  # (see TranslationServices::CostEstimate): nothing is sent that is not to be translated.
  #
  # The key (GOOGLE_TRANSLATE_API_KEY) should be restricted to the Cloud Translation API in the Google Cloud
  # console, where a daily quota and a budget alert are also to be set: they are the safety net against a
  # loop that would spend. It travels in a header, not in the url, so that it does not reach any log.
  #
  # Errors are raised, never swallowed: the job (TranslatorJob) is retried by Sidekiq, and nothing is stored,
  # instead of an empty translation that nobody would notice.
  class GoogleClient
    ENDPOINT = URI('https://translation.googleapis.com/language/translate/v2').freeze
    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 15
    # Every request is instrumented under this name, with the number of characters sent and the target language (never
    # the text). The characters of the requests that succeed are those billed: TranslationServices::Backfill counts them.
    INSTRUMENTATION = 'translate.cloud_translation'.freeze

    class Error < StandardError; end

    # @param status [Integer, nil] the HTTP status, nil when the service could not be reached
    class RequestFailed < Error
      attr_reader :status

      def initialize message, status: nil
        super(message)
        @status = status
      end

      # Worth trying again: the service is unreachable, overloaded, or the quota is exhausted (it resets).
      # Not worth it: the key is refused, the request is invalid.
      def retryable?
        status.nil? || [408, 429].include?(status) || status >= 500
      end
    end

    def self.api_key
      ENV['GOOGLE_TRANSLATE_API_KEY'].presence
    end

    def self.configured?
      api_key.present?
    end

    # @param text [String] plain text (not html: the html is cut into texts by Translatable)
    # @param source [String, Symbol, nil] nil: the language is detected by the service
    # @param target [String, Symbol]
    # @return [String] the translated text, as is (format=text: no html entity)
    def self.translate text, source:, target:
      new.translate(text, source: source, target: target)
    end

    def initialize api_key: self.class.api_key
      @api_key = api_key
    end

    def translate text, source:, target:
      raise Error, 'GOOGLE_TRANSLATE_API_KEY is not set' if @api_key.blank?

      ActiveSupport::Notifications.instrument(INSTRUMENTATION, characters: text.to_s.length, target: target.to_s) do
        body = { q: [text], target: target.to_s, format: 'text' }
        body[:source] = source.to_s if source.present?

        response = post(body)
        translated = parse(response).dig('data', 'translations', 0, 'translatedText')

        raise RequestFailed.new('Cloud Translation answered without translation', status: response.code.to_i) if translated.nil?

        translated
      end
    end

    private

    def post body
      request = Net::HTTP::Post.new(ENDPOINT, 'Content-Type' => 'application/json', 'X-Goog-Api-Key' => @api_key)
      request.body = body.to_json

      Net::HTTP.start(ENDPOINT.host, ENDPOINT.port, use_ssl: true, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) do |http|
        http.request(request)
      end
    rescue Timeout::Error, SystemCallError, SocketError, OpenSSL::SSL::SSLError, IOError => e
      raise RequestFailed, "Cloud Translation unreachable: #{e.class}"
    end

    # never puts the text in the message of an error: it may be a private text, and the errors go to Sentry
    def parse response
      json = JSON.parse(response.body.to_s)

      return json if response.code == '200'

      error = json['error'] || {}
      raise RequestFailed.new("Cloud Translation HTTP #{response.code}: #{error['status']} #{error['message']}".strip, status: response.code.to_i)
    rescue JSON::ParserError
      raise RequestFailed.new("Cloud Translation HTTP #{response.code}: not json", status: response.code.to_i)
    end
  end
end
