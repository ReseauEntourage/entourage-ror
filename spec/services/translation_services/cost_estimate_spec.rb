require 'rails_helper'

describe TranslationServices::CostEstimate do
  let(:now) { Time.zone.local(2026, 12, 14, 10) }
  let(:in_november) { Time.zone.local(2026, 11, 10, 12) }
  let(:author) { create(:public_user, lang: 'fr') }

  def estimate
    described_class.call(months: 1, now: now)
  end

  def line(result, source, kind = '')
    result[:months].first.lines.find { |l| l.source == source && l.kind == kind }
  end

  it 'counts the characters of the texts times the number of target languages' do
    outing = create(:outing, user: author, title: 'Foo', description: '<p>Bar</p>', created_at: in_november)

    expect(line(estimate, 'Entourage/outing')).to have_attributes(records: 1, characters: 6, billed: 6 * 7)
  end

  it 'translates an author whose language is not supported into the 8 languages' do
    create(:outing, user: create(:public_user, lang: 'pt'), title: 'Foo', description: 'Bar', created_at: in_november)

    expect(line(estimate, 'Entourage/outing')).to have_attributes(characters: 6, billed: 6 * 8)
  end

  it 'separates the private conversations from the group messages, and leaves them out of the scenarios' do
    create(:chat_message, messageable: create(:conversation), user: author, content: 'Secret', created_at: in_november)
    create(:chat_message, messageable: create(:neighborhood), user: author, content: 'Salut', created_at: in_november)

    result = estimate

    expect(line(result, 'ChatMessage/Entourage/conversation', 'text')).to have_attributes(characters: 6)
    expect(line(result, 'ChatMessage/Neighborhood', 'text')).to have_attributes(characters: 5)
    expect(result[:scenarios]['tout ce qui est traduit aujourd’hui'][:monthly_billed]).to eq [(6 + 5) * 7]
    expect(result[:scenarios]['sans les conversations privées'][:monthly_billed]).to eq [5 * 7]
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
