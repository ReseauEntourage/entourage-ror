module TranslationServices
  # The translation of a text already asked for, kept in Redis for a month. Only for the texts sent to many
  # conversations (the broadcasts), where the same text would be billed once per recipient.
  #
  # The key is the digest of the text: the text itself is never a key. If Redis does not answer, the text is
  # translated without memo.
  class Memo
    TTL = 30.days

    def self.fetch text, source:, target:
      key = key(text, source, target)

      cached = read(key)
      return cached if cached

      yield.tap { |translated| write(key, translated) }
    end

    def self.key text, source, target
      "translation_memo:#{Digest::SHA256.hexdigest([source, target, text].join("\0"))}"
    end

    def self.read key
      $redis.get(key)
    rescue Redis::BaseError
      nil
    end

    def self.write key, translated
      $redis.set(key, translated, ex: TTL.to_i) if translated.present?
    rescue Redis::BaseError
      nil
    end
  end
end
