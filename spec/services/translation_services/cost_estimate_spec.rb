require 'rails_helper'

describe TranslationServices::CostEstimate do
  let(:now) { Time.zone.local(2026, 12, 14, 10) }
  let(:in_november) { Time.zone.local(2026, 11, 10, 12) }
  let(:author) { create(:public_user, lang: 'fr') }

  # the languages a text is translated into: all of the app but the one of the author (French)
  let(:targets) { Translation::LANGUAGES.size - 1 }

  def estimate
    described_class.call(months: 1, now: now)
  end

  def line(result, source, kind = '')
    result[:months].first.lines.find { |l| l.source == source && l.kind == kind }
  end

  it 'counts the characters of the texts times the number of target languages' do
    outing = create(:outing, user: author, title: 'Foo', description: '<p>Bar</p>', created_at: in_november)

    expect(line(estimate, 'Entourage/outing')).to have_attributes(records: 1, characters: 6, billed: 6 * targets)
  end

  it 'translates an author whose language is not supported into all the languages' do
    create(:outing, user: create(:public_user, lang: 'pt'), title: 'Foo', description: 'Bar', created_at: in_november)

    expect(line(estimate, 'Entourage/outing')).to have_attributes(characters: 6, billed: 6 * Translation::LANGUAGES.size)
  end

  it 'separates the private conversations from the group messages, and leaves them out of the scenarios' do
    create(:chat_message, messageable: create(:conversation), user: author, content: 'Secret', created_at: in_november)
    create(:chat_message, messageable: create(:neighborhood), user: author, content: 'Salut', created_at: in_november)

    result = estimate

    expect(line(result, 'ChatMessage/Entourage/conversation', 'text')).to have_attributes(characters: 6)
    expect(line(result, 'ChatMessage/Neighborhood', 'text')).to have_attributes(characters: 5)
    scenarios = result[:scenarios]
    expect(scenarios.values.first[:monthly_billed]).to eq [(6 + 5) * targets]
    expect(scenarios['sans les conversations privées'][:monthly_billed]).to eq [5 * targets]
  end

  it 'counts a private conversation only for the language of the other participant, when it differs' do
    english = create(:public_user, lang: 'en')
    french = create(:public_user, lang: 'fr')
    mixed = create(:conversation, participants: [author, english])
    same = create(:conversation, participants: [author, french])
    create(:chat_message, messageable: mixed, user: author, content: 'Bonjour', created_at: in_november)
    create(:chat_message, messageable: same, user: author, content: 'Salut toi', created_at: in_november)

    result = estimate
    month = result[:months].first

    expect(month.private_lines.map { |l| [l.kind, l.records, l.characters, l.billed] }).to eq [['text', 1, 7, 7]]
    expect(result[:scenarios].values.map { |s| s[:monthly_billed].first }).to include(7)
  end

  it 'counts a broadcast once per language, however many recipients' do
    3.times do
      conversation = create(:conversation, participants: [author, create(:public_user, lang: 'en')])
      create(:chat_message, messageable: conversation, user: author, content: 'Annonce', message_type: 'broadcast', conversation_message_broadcast_id: 1, created_at: in_november)
    end

    month = estimate[:months].first

    expect(month.private_lines.first).to have_attributes(kind: 'broadcast', records: 3, billed: 21)
    expect(month.broadcasts).to have_attributes(records: 1, characters: 7, billed: 7)
  end

  it 'leaves out what is not in the month, the deleted messages and the empty ones' do
    group = create(:neighborhood)
    create(:chat_message, messageable: group, user: author, content: 'Trop tôt', created_at: Time.zone.local(2026, 10, 31, 23))
    create(:chat_message, messageable: group, user: author, content: 'Supprimé', status: :deleted, created_at: in_november)

    expect(estimate[:months].first.lines.select { |l| l.source.start_with?('ChatMessage') }).to be_empty
  end

  it 'costs nothing under the free tier and 20 USD per million characters above' do
    expect(described_class.cost(400_000)).to eq 0
    expect(described_class.cost(1_500_000)).to eq 20.0
  end

end
