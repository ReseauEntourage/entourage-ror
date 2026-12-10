require 'rails_helper'

# « Pourquoi cette suggestion » pour un besoin (change add-need-suggestions)
RSpec.describe NextSteps::Reasons do
  let(:title) { 'Un manteau chaud' }

  def phrases user, code, need_title: title
    described_class.new(user).phrases(codes: [code], need_title: need_title)
  end

  it 'names the request next to the contents that may help' do
    user = create(:public_user, lang: 'fr')

    expect(phrases(user, 'content_for_need').first[:text]).to eq('Ces lectures peuvent vous aider pour votre demande « Un manteau chaud ».')
  end

  it 'uses the gentle variant for a person who asked for help' do
    user = create(:ask_for_help_user, lang: 'fr')

    expect(phrases(user, 'content_for_need').first[:text]).to include('à votre rythme')
  end

  it 'names the offer next to the request that may match it' do
    user = create(:offer_help_user, lang: 'fr')

    expect(phrases(user, 'request_for_your_offer').first[:text]).to eq('Cette demande peut correspondre à votre proposition « Un manteau chaud ».')
  end

  it 'speaks English to an English user' do
    user = create(:public_user, lang: 'en')

    expect(phrases(user, 'request_for_your_offer').first[:text]).to match(/offer/i)
  end

  it 'writes nothing without the title of the need' do
    user = create(:public_user, lang: 'fr')

    expect(phrases(user, 'content_for_need', need_title: nil)).to be_empty
    expect(phrases(user, 'request_for_your_offer', need_title: '')).to be_empty
  end
end
