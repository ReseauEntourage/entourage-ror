require 'rails_helper'

describe Translation do
  describe '#translate' do
    let(:translation) { Translation.new(from_lang: 'fr', fr: { 'content' => 'Bonjour' }, en: { 'content' => 'Hello' }) }

    it { expect(translation.translate(field: :content, lang: :en)).to eq 'Hello' }
    it { expect(translation.translate(field: :content, lang: 'fr')).to eq 'Bonjour' }
    # German and Ukrainian are no longer translated into: nothing stored, the caller falls back on the original
    it { expect(translation.translate(field: :content, lang: :uk)).to be_nil }
    # a user language that is not a column must not raise: the notification would be lost
    it { expect(translation.translate(field: :content, lang: :pt)).to be_nil }
  end

  describe '.text_presence' do
    it { expect(Translation.text_presence('Hello')).to eq('Hello') }
    it { expect(Translation.text_presence('<p>Hello</p>')).to eq('<p>Hello</p>') }

    context 'failed translation' do
      it { expect(Translation.text_presence(nil)).to be_nil }
      it { expect(Translation.text_presence('')).to be_nil }
      it { expect(Translation.text_presence('<p></p>')).to be_nil }
      it { expect(Translation.text_presence('<p dir="ltr"> </p><br>')).to be_nil }
      it { expect(Translation.text_presence('<p>&nbsp;</p>')).to be_nil }
    end
  end
end
