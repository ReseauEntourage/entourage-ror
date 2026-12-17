require 'rails_helper'

describe TranslationServices::BackfillEstimate do
  let(:now) { Time.zone.local(2026, 12, 14, 10) }
  let(:in_december) { Time.zone.local(2026, 12, 5, 12) }
  let(:in_november) { Time.zone.local(2026, 11, 10, 12) }
  let(:author) { create(:public_user, lang: 'fr') }

  def estimate months: 2
    described_class.call(months: months, now: now)
  end

  # creating a record already saves its (untranslated) row: this one is completed
  # the languages a text of a French author is translated into: all of the app but French (en, es, ar)
  let(:targets) { Translation::LANGUAGES.size - 1 }

  def stored record, **languages
    Translation.find_or_initialize_by(instance: record).tap { |translation| translation.update!(from_lang: 'fr', **languages) }
  end

  def line result, source, month_index
    result[:months][month_index].lines.find { |l| l.source == source }
  end

  it 'counts a text without translation row for each language it should be translated into' do
    create(:neighborhood, user: author, name: 'Foo', description: '<p>Bar</p>', created_at: in_december)

    expect(line(estimate, 'Neighborhood', 1)).to have_attributes(records: 1, incomplete: 1, billed: 6 * targets)
  end

  it 'counts only the languages that are blank in an existing row' do
    neighborhood = create(:neighborhood, user: author, name: 'Foo', description: 'Bar', created_at: in_december)
    stored(neighborhood,
      fr: { 'name' => 'Foo', 'description' => 'Bar' },
      en: { 'name' => 'Foo+en', 'description' => 'Bar+en' },
      es: { 'name' => '<p></p>', 'description' => '' }
    )

    # en is done. es has tags only for the name and a blank description: both missing. ar is absent: both missing.
    # 2 languages x 3 characters, for each of the two fields
    expect(line(estimate, 'Neighborhood', 1)).to have_attributes(records: 1, incomplete: 1, billed: 2 * 3 + 2 * 3)
  end

  it 'does not count twice a record that has two rows' do
    neighborhood = create(:neighborhood, user: author, name: 'Foo', description: 'Bar', created_at: in_december)
    Translation.create!(instance: neighborhood, from_lang: 'fr')

    expect(line(estimate, 'Neighborhood', 1)).to have_attributes(records: 1, billed: 6 * targets)
  end

  it 'counts nothing for a text that is completely translated' do
    neighborhood = create(:neighborhood, user: author, name: 'Foo', description: 'Bar', created_at: in_december)
    stored(neighborhood, **Translation::LANGUAGES.to_h { |lang| [lang, { 'name' => 'Foo', 'description' => 'Bar' }] })

    expect(line(estimate, 'Neighborhood', 1)).to have_attributes(records: 1, incomplete: 0, billed: 0)
  end

  it 'counts the messages of the groups, not those of the private conversations of the same language' do
    create(:chat_message, messageable: create(:neighborhood), user: author, content: 'Salut', created_at: in_december)
    create(:chat_message, messageable: create(:conversation, participants: [author, create(:public_user, lang: 'fr')]), user: author, content: 'Secret', created_at: in_december)

    result = estimate

    expect(line(result, 'ChatMessage/Neighborhood', 1)).to have_attributes(records: 1, billed: 5 * targets)
    expect(result[:months][1].lines.map(&:source)).not_to include(a_string_matching(/conversation/))
  end

  it 'counts a private conversation between users of different languages, for the language of the other one' do
    english = create(:public_user, lang: 'en')
    create(:chat_message, messageable: create(:conversation, participants: [author, english]), user: author, content: 'Bonjour', created_at: in_december)

    expect(line(estimate, 'ChatMessage/Entourage/conversation (langues différentes)', 1)).to have_attributes(records: 1, incomplete: 1, billed: 7)
  end

  it 'groups by month and accumulates the cost from the most recent month back' do
    create(:neighborhood, user: author, name: 'Foo', description: 'Bar', created_at: in_november)
    create(:neighborhood, user: author, name: 'Foo', description: 'Bar', created_at: in_december)

    result = estimate

    expect(result[:months].map { |m| m.month.to_s }).to eq %w[2026-11-01 2026-12-01]
    expect(result[:cumulative].keys).to eq [1, 2]
    expect(result[:cumulative][2][:billed]).to eq(result[:months].sum(&:billed))
  end
end
