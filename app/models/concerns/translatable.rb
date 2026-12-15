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

  # Records the translation in the translations table.
  #
  # The row is ALWAYS saved, even when nothing is translated (no key, translations disabled, private conversation
  # of users who read the same language) or when the service fails: the notification of a new chat message is
  # triggered by the creation of its Translation row (PushNotificationTriggerObserver), so a message whose
  # translation did not happen must still be notified, with its original text. What could be translated before a
  # failure is kept (nothing empty is ever stored), and the error is raised after the save, so that the job is
  # retried and finishes the translation without notifying a second time (the row exists, it is only updated).
  def translate!
    return unless translation_keys.any?

    translation = Translation.find_or_initialize_by(instance: self)
    translation.from_lang = from_lang
    failure = nil

    begin
      translation_keys.each do |translation_key|
        translate_field!(translation, translation_key)
      end
    rescue TranslationServices::GoogleClient::Error => e
      failure = e
    end

    saved = translation.save
    raise failure if failure

    saved
  end

  # is the service to be called at all?
  def translation_enabled?
    !Translation.disable_on_write? && TranslationServices::GoogleClient.configured?
  end

  def translate_field! translation, translation_key
    return unless self.has_attribute?(translation_key)
    return unless original_text = self.send(translation_key)
    return unless original_text.present?

    unchanged = unchanged_source?(translation, translation_key, original_text)

    targets = translation_enabled? ? languages_to_translate : []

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
  #
  # Only the text is translated, node by node; the tags and their attributes are left as they are. The messages
  # contain links and mentions of users (<a href=".../app/users/<id>">@Jean D.</a>): what is not to be translated
  # is not sent (see #translatable_text?), and the spaces around each text are kept, otherwise
  # "Bonjour <a>@Jean</a>, merci" would become "Hello<a>@Jean</a>, thanks".
  def html_translation content, lang
    doc = Nokogiri::HTML.fragment(content)

    doc.traverse do |node|
      next unless node.text? && translatable_text?(node)

      text = node.content
      node.content = [text[/\A\s*/], text_translation(text.strip, lang), text[/\s*\z/]].join
    end

    doc.to_html
  end

  # Not translated: blanks, the name of a mentioned user (a translation would change or transliterate a name), and
  # a text that is only a url (a link whose label is its address).
  def translatable_text? node
    text = node.content.strip

    return false if text.empty?
    return false if node.ancestors('a').any? { |anchor| anchor['href'].to_s.include?('app/users') }
    return false if text.match?(%r{\A(https?://|www\.)\S+\z})

    true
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

    # reads the column of any language, also of those that are no longer translated into (what is stored stays)
    Translation.text_presence(translation.translate(field: field, lang: lang)) || self[field]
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
