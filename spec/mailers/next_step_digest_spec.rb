require 'rails_helper'

# 5.1: the weekly suggestion digest
describe MemberMailer, '#next_step_digest', type: :mailer do
  let(:user) { create(:public_user, first_name: 'Alice') }
  let(:group) { create(:neighborhood) }
  let(:hero) { create(:next_step, user: user, kind: 'neighborhood', target_type: 'Neighborhood', target_id: group.id, reason_codes: %w[local_group]) }
  let(:notification) { create(:next_step_notification, user: user, channel: 'email', next_step: hero) }
  let(:variables) { NextSteps::Notifications::Content.new(user, hero: hero, others: []).variables }
  let(:mail) { described_class.next_step_digest(notification, variables) }
  let(:json_variables) { JSON.parse(mail['X-MJ-Vars'].value) }

  # in production, the share links and the webapp share the host whose URLs mailjet_email signs in
  around { |example| with_env('MOBILE_HOST' => 'https://www.entourage.social', 'WEBSITE_URL' => 'https://www.entourage.social') { example.run } }

  it 'uses the digest template, campaign and unsubscribe category' do
    expect(mail['X-MJ-TemplateID'].value).to eq('14519704')
    expect(mail['X-Mailjet-Campaign'].value).to eq('next_step_digest')
    expect(JSON.parse(mail['X-MJ-EventPayload'].value)).to eq(
      'next_step_notification_id' => notification.id,
      'type' => 'next_step_digest',
      'user_id' => user.id,
      'unsubscribe_category' => 'next_step_digest'
    )
  end

  it 'sends the content variables, the first name and the unsubscribe link of the digest, and nothing else' do
    expect(json_variables.keys).to match_array(variables.keys.map(&:to_s) + %w[first_name unsubscribe_url])
    expect(json_variables['first_name']).to eq('Alice')
    expect(json_variables['hero_url']).to eq(group.share_url)
    expect(json_variables['unsubscribe_url']).to eq(EmailPreferencesService.update_url(user: user, accepts_emails: false, category: :next_step_digest))
  end

  it 'puts no login token in any link' do
    expect(group.share_url).to start_with('https://www.entourage.social/app/')
    expect(mail['X-MJ-Vars'].value).not_to include('auth=')
    expect(json_variables.keys).not_to include('login_link', 'webapp_login_link', 'user_id')
  end

  it 'sends nothing to a user unsubscribed from the digest' do
    EmailPreferencesService.update_subscription(user: user, subscribed: false, category: :next_step_digest)

    expect(mail.message).to be_a(ActionMailer::Base::NullMail)
  end

  it 'still sends to a user unsubscribed from the weekly planning only' do
    EmailPreferencesService.update_subscription(user: user, subscribed: false, category: :default)

    expect(mail.to).to eq([user.email])
  end
end
