module Translatable
  extend ActiveSupport::Concern

  TRANSLATION_KEYS = {
    chat_message: [:content],
    entourage: [:title, :description],
    neighborhood: [:name, :description]
  }

  included do
    has_one :translation, as: :instance
  end

  # Nothing to translate, or nobody to translate it for: the private conversations between users are only
  # translated when the other participants read another language (see #languages_to_translate), so that
  # most of them never reach the service.
  def translatable?
    return false unless translation_keys.any?
    return true unless private_conversation_message?

    languages_to_translate.any?
  end

  # the languages a text is translated into, the language of its author excepted (it is stored as is)
  # - a group content (action, outing, neighborhood, message of a group): all the languages of the app;
  # - a message of a private conversation: the languages of the other participants, when they differ
  #   from the one of the author.
  def languages_to_translate
    languages = private_conversation_message? ? participants_languages : Translation::LANGUAGES

    languages.reject { |language| language == from_lang.to_sym }
  end

  def private_conversation_message?
    is_a?(ChatMessage) && messageable_type == 'Entourage' && messageable.try(:conversation?)
  end

  # records translation in translations table
  def translate!
    return unless translatable?
    return unless TranslationServices::GoogleClient.configured?

    translation = Translation.find_or_initialize_by(instance: self)
    translation.from_lang = from_lang

    translation_keys.each do |translation_key|
      translate_field!(translation, translation_key)
    end

    translation.save
  end

  def translate_field! translation, translation_key
    return unless self.has_attribute?(translation_key)
    return unless original_text = self.send(translation_key)
    return unless original_text.present?

    unchanged = unchanged_source?(translation, translation_key, original_text)

    targets = languages_to_translate

    Translation::LANGUAGES.each do |language|
      next unless language == from_lang.to_sym || targets.include?(language)
      next if unchanged && language != from_lang.to_sym && translated?(translation, translation_key, language)

      translation.translate!(
        lang: language,
        field: translation_key,
        translation: language == from_lang.to_sym ? original_text : html_translation(original_text, language)
      )
    end
  end

  # translate html into lang
  def html_translation content, lang
    doc = Nokogiri::HTML.fragment(content)

    doc.traverse do |node|
      if node.text? && !node.content.strip.empty?
        node.content = text_translation(node.content.strip, lang)
      end
    end

    doc.to_html
  end

  # The service is paid by the character: what is already translated, from the same text, is not sent again
  # (a record edited on one field, a job retried after a failure).
  def unchanged_source? translation, translation_key, original_text
    return false unless translation.persisted?
    return false unless Translation::LANGUAGES.include?(from_lang.to_sym)

    translation.with_lang(from_lang)[translation_key.to_s] == original_text
  end

  def translated? translation, translation_key, language
    Translation.text_presence(translation.with_lang(language)[translation_key.to_s]).present?
  end

  # translate text into lang. Raises (TranslationServices::GoogleClient::Error) when the service fails: the
  # job is retried, nothing is stored.
  def text_translation text, lang
    lang ||= Translation::DEFAULT_LANG
    # the language of an author may not be one of the app: the service detects it
    source = Translation::LANGUAGES.include?(from_lang.to_sym) ? from_lang : nil

    return TranslationServices::GoogleClient.translate(text, source: source, target: lang) unless is_a?(ChatMessage) && broadcast?

    # the same text is sent to thousands of conversations: it is translated once per language
    TranslationServices::Memo.fetch(text, source: source, target: lang) do
      TranslationServices::GoogleClient.translate(text, source: source, target: lang)
    end
  end

  # the languages of the other participants of a private conversation, those of the app only: a language
  # that the app does not translate (e.g. "pt") is read in the original
  def participants_languages
    ids = messageable.join_requests.accepted.where.not(user_id: user_id).pluck(:user_id)

    User.where(id: ids).pluck(:lang).map { |lang| lang.presence || Translation::DEFAULT_LANG.to_s }
      .uniq.map(&:to_sym).select { |lang| Translation::LANGUAGES.include?(lang) }
  end

  def field_to_lang field, lang
    return self[field] unless translation
    return self[field] unless t = translation.send(lang)

    Translation.text_presence(t[field]) || self[field]
  end

  def completed_translations
    return 0 unless translation

    translation.completed_translations
  end

  def from_lang
    return @from_lang if @from_lang.present?
    return @from_lang = Translation::DEFAULT_LANG unless respond_to?(:user) && user.lang

    @from_lang = user.lang
  end

  def translation_keys
    return TRANSLATION_KEYS[:chat_message] if is_a?(ChatMessage)
    return TRANSLATION_KEYS[:entourage] if is_a?(Entourage)
    return TRANSLATION_KEYS[:neighborhood] if is_a?(Neighborhood)

    []
  end
end
