class Translation < ApplicationRecord
  DEFAULT_LANG = :fr
  # :de, :uk, :pl and :ro are left out for now (temporarily): almost nobody reads them (a handful of users in the last
  # months), put them back to translate into them again. Their columns and what is already stored stay readable.
  LANGUAGES = [:fr, :en, :es, :ar]

  belongs_to :instance, polymorphic: true

  LANGUAGES.each do |language|
    # allow: record.fr.content for example
    define_method(language) do
      OpenStruct.new(self[language])
    end
  end

  def fr?
    from_lang.to_sym == :fr
  end

  def foreign?
    !fr?
  end

  # allow: record.fr.content for example
  def with_lang language
    OpenStruct.new(self[language])
  end

  def translate field:, lang:
    return unless field && lang

    # a user language that is not a column (e.g. "pt") has no translation: the caller falls back on the original.
    # It must not raise: a notification is built from this, and the error would stop it for every recipient.
    self[lang].to_h[field.to_s]
  end

  def translate! field:, lang:, translation:
    return unless field

    lang = DEFAULT_LANG unless LANGUAGES.include?(lang.to_sym)

    self[lang][field.to_s] = translation
  end

  def completed_translations
    return 0 unless from_lang.present?

    (LANGUAGES - [from_lang.to_sym]).map do |lang|
      self[lang].present? ? 1 : 0
    end.sum
  end

  def self.disable_on_write?
    ENV['DISABLE_TRANSLATIONS_ON_WRITE'] == 'true'
  end

  def self.disable_on_read?
    ENV['DISABLE_TRANSLATIONS_ON_READ'] == 'true'
  end

  # a failed translation is stored as "" or, for html content, as the bare tags ("<p></p>")
  def self.text_presence value
    value if value.to_s.gsub(/<[^>]*>|&nbsp;/, '').present?
  end
end
