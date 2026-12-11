require 'rails_helper'

describe UserServices::StagingTestPhone do
  let(:test_phone) { '+33639981234' }
  let(:real_phone) { '+33612345678' }
  let(:staging) { true }

  before { allow(EnvironmentHelper).to receive(:staging?).and_return(staging) }

  describe '.fixed_code_for' do
    it { expect(described_class.fixed_code_for(test_phone)).to eq('000000') }
    it { expect(described_class.fixed_code_for('06 39 98 12 34')).to eq('000000') }
    it { expect(described_class.fixed_code_for('0639981234')).to eq('000000') }
    it { expect(described_class.fixed_code_for(real_phone)).to be_nil }
    it { expect(described_class.fixed_code_for('+33639971234')).to be_nil }
    it { expect(described_class.fixed_code_for('+336399812345')).to be_nil }
    it { expect(described_class.fixed_code_for(nil)).to be_nil }

    context 'outside of staging' do
      let(:staging) { false }

      it { expect(described_class.fixed_code_for(test_phone)).to be_nil }
    end
  end

  describe 'UserServices::SmsCode#code' do
    it { expect(UserServices::SmsCode.new.code(phone: test_phone)).to eq('000000') }
    it { expect(UserServices::SmsCode.new.code(phone: real_phone)).to match(/\A\d{6}\z/) }
    it { expect(UserServices::SmsCode.new.code).to match(/\A\d{6}\z/) }

    context 'outside of staging' do
      let(:staging) { false }

      it 'stays random for a test number' do
        codes = Array.new(5) { UserServices::SmsCode.new.code(phone: test_phone) }
        expect(codes.uniq.size).to be > 1
      end
    end
  end

  describe 'UserServices::SmsCode#regenerate_sms!' do
    let(:user) { FactoryBot.create(:public_user, phone: test_phone, sms_code: '123456') }

    it { expect(UserServices::SmsCode.new.regenerate_sms!(user: user)).to eq('000000') }

    context 'outside of staging' do
      let(:staging) { false }

      it { expect(UserServices::SmsCode.new.regenerate_sms!(user: user)).not_to eq('000000') }
    end
  end
end
