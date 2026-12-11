require 'rails_helper'
include CommunityHelper

# Parcours des tests automatisés mobile en préprod : création de compte puis
# première connexion avec un numéro de test, sans lire le SMS.
RSpec.describe Api::V1::UsersController, type: :controller do
  include HmacSignatureHelper
  render_views

  before { ENV['DISABLE_CRYPT'] = 'FALSE' }
  after { ENV['DISABLE_CRYPT'] = 'TRUE' }

  let(:staging) { true }
  let(:phone) { '+33639981234' }

  before { allow(EnvironmentHelper).to receive(:staging?).and_return(staging) }

  def sign_up
    sign_user_creation_request(phone: phone)
    post 'create', params: { user: { phone: phone } }
  end

  def sign_in(code)
    post 'login', params: { user: { phone: phone, sms_code: code }, format: 'json' }
  end

  context 'in staging with a test number' do
    it 'signs up then signs in for the first time with 000000' do
      sign_up
      expect(response.status).to eq(201)

      sign_in('000000')
      expect(response.status).to eq(200)
      expect(JSON.parse(response.body)['first_sign_in']).to be true
    end

    it 'keeps the fixed code when the code is regenerated' do
      sign_up
      patch 'code', params: { id: 'me', user: { phone: phone }, code: { action: 'regenerate' }, format: :json }
      expect(response.status).to eq(200)

      sign_in('000000')
      expect(response.status).to eq(200)
    end
  end

  context 'in staging with a regular number' do
    let(:phone) { '+33612345678' }

    it 'does not accept 000000' do
      sign_up
      sign_in('000000')
      expect(response.status).to eq(401)
    end
  end

  context 'outside of staging with a test number' do
    let(:staging) { false }

    it 'does not accept 000000' do
      sign_up
      expect(response.status).to eq(201)

      sign_in('000000')
      expect(response.status).to eq(401)
    end
  end
end
