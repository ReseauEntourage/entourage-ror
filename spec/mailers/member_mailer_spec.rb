require 'rails_helper'

def expect_json_eq a, b
  expect(JSON.parse(a)).to eq JSON.parse(JSON.fast_generate(b))
end

def default_variables
  auth_token = UserServices::UserAuthenticator.auth_token(user)

  {
    first_name: user.first_name,
    user_id: UserServices::EncodedId.encode(user.id),
    webapp_login_link: "https://www.entourage.social/app?auth=#{auth_token}",
    login_link: "https://www.entourage.social/deeplink/feed?auth=#{auth_token}",
    unsubscribe_url: EmailPreferencesService.update_url(user: user, accepts_emails: false, category: :default)
  }
end

def expect_mailjet_email opts={}, &block
  let(:options) do
    options = opts.merge(instance_eval(&block)).reverse_merge(
      from: %("Le Réseau Entourage" <guillaume@entourage.social>),
      variables: {},
      payload: {}
    )

    options[:variables].reverse_merge!(default_variables)

    options[:payload].reverse_merge!(
      type: options[:campaign_name],
      user_id: user.id,
      unsubscribe_category: :default
    )
    options
  end

  context 'when user has no email' do
    before { user.update_column(:email, nil) }
    it { expect(mail.message).to be_a ActionMailer::Base::NullMail }
  end

  it { expect(mail.subject).to be nil }
  it { expect(mail[:from].value).to eq options[:from] }
  it { expect(mail.to).to eq [user.email] }
  it { expect(mail.subject).to be nil }
  it { expect(mail['X-MJ-TemplateID'].value).to eq options[:template_id].to_s }
  it { expect(mail['X-MJ-TemplateLanguage'].value).to eq '1' }
  it { Timecop.freeze; expect_json_eq mail['X-MJ-Vars'].value, options[:variables] }
  it { expect_json_eq mail['X-MJ-EventPayload'].value, options[:payload] }
  it { expect(mail['X-Mailjet-Campaign'].value).to eq options[:campaign_name].to_s }
end

describe MemberMailer, type: :mailer do
  let(:user) { create :public_user }

  context 'when first_name is not capitalized' do
    let(:user) { create :public_user, first_name: ' bob' }
    let(:mail) { MemberMailer.mailjet_email(to: user, template_id: 0, campaign_name: :c) }
    let(:json_variables) { JSON.parse(mail['X-MJ-Vars'].value) }
    it { expect(json_variables['first_name']).to eq 'Bob' }
  end

  describe '#poi_report' do
    let!(:poi) { create :poi }
    let!(:user) { create :pro_user }
    let!(:message) { 'message' }
    let!(:poi_report_email) { 'report_email' }
    before { ENV['POI_REPORT_EMAIL'] = poi_report_email }
    after { ENV.delete('POI_REPORT_EMAIL') }
    subject { MemberMailer.poi_report(poi, user, message) }

    it { expect(subject.from).to eq ['contact@entourage.social'] }
    it { expect(subject.to).to eq [poi_report_email] }
    it { expect(subject.subject).to eq 'Correction de POI' }
    it { expect(subject.body.encoded).to match "L'utilisateur #{user.full_name} ##{user.id} voudrait soumettre une correction sur le POI #{poi.name} ##{poi.id}" }
    it { expect(subject.body.encoded).to match message }
  end

  describe '#first_steps_invitation' do
    let(:mail) { MemberMailer.first_steps_invitation(user) }
    let!(:outing) { create(:outing, :outing_class, online: true, title: 'Session premiers pas', sf_category: :welcome_entourage_local) }

    expect_mailjet_email do
      {
        from: %("Le Réseau Entourage" <communaute@entourage.social>),
        template_id: 7996265,
        campaign_name: :first_steps_invitation,
        variables: {
          outings: [{
            name: 'Session premiers pas',
            address: '',
            date: I18n.l(outing.metadata[:starts_at].to_date, format: :short),
            hour: outing.metadata[:starts_at].strftime('%Hh%M'),
            image_url: '',
            url: outing.share_url,
            women_only: false
          }]
        }
      }
    end
  end

  describe 'template keys required by Mailjet' do
    # Mailjet blocks a message ("error in template language") when the template
    # tests a key that the variables do not define, so these must always be sent.
    let(:keys) { %w(address image_url) }

    it 'sends address and image_url as strings in first_steps_invitation' do
      create(:outing, :outing_class, online: true, title: 'Session premiers pas', sf_category: :welcome_entourage_local, event_url: 'https://meet.example.org/a')
      outing_vars = JSON.parse(MemberMailer.first_steps_invitation(user)['X-MJ-Vars'].value)['outings'].first

      expect(outing_vars['address']).to eq 'https://meet.example.org/a'
      expect(keys.map { |k| outing_vars[k] }).to all(be_a(String))
    end

    it 'sends address, image_url and women_only in first_steps_papotages_invitation' do
      papotage = create(:outing, :outing_class, online: true, title: 'Papotage du mardi', event_url: 'https://meet.example.org/b', reserved_female: true)
      outing_vars = JSON.parse(MemberMailer.first_steps_papotages_invitation(user, [papotage])['X-MJ-Vars'].value)['outings'].first

      expect(outing_vars['address']).to eq 'https://meet.example.org/b'
      expect(outing_vars['women_only']).to eq true
      expect(keys.map { |k| outing_vars[k] }).to all(be_a(String))
    end
  end

  describe '#action_follow_up_day_15' do
    # The Mailjet template (452754) reads {{var:entourage_title}} in its subject and
    # preview, and {{var:action.title}} / {{var:action.url}} in its body: the keys
    # below must stay in the variables, or Mailjet blocks the message
    # ("error in template language"). A bare {{action.title}} in the template can
    # never be resolved, whatever is sent: it must be prefixed with var:.
    let(:action) { create(:contribution, user: user, title: 'Cours de français') }
    let(:mail) { MemberMailer.action_follow_up_day_15(action) }
    let(:vars) { JSON.parse(mail['X-MJ-Vars'].value) }

    it 'uses the follow-up template and campaign' do
      expect(mail['X-MJ-TemplateID'].value).to eq '452754'
      expect(mail['X-Mailjet-Campaign'].value).to eq 'action_suivi_j_10'
    end

    it 'sends the action as entourage_title / entourage_share_url and as an action hash' do
      expect(vars).to include(
        'entourage_title' => 'Cours de français',
        'entourage_share_url' => action.share_url,
        'action' => { 'title' => 'Cours de français', 'url' => action.share_url }
      )
    end

    it 'is sent to the author of the action' do
      expect(mail.to).to eq [user.email]
    end
  end

  describe '#papotages_invitation_j7' do
    let(:mail) { MemberMailer.papotages_invitation_j7(user) }
    let!(:outing) { create(:outing, :outing_class, online: true, title: 'Papotage solidaire') }

    expect_mailjet_email do
      {
        from: %("Le Réseau Entourage" <communaute@entourage.social>),
        template_id: 8016225,
        campaign_name: :papotages_invitation_j7,
        variables: {
          outings: [{
            name: 'Papotage solidaire',
            address: '',
            date: I18n.l(outing.metadata[:starts_at].to_date, format: :short),
            hour: outing.metadata[:starts_at].strftime('%Hh%M'),
            image_url: '',
            url: outing.share_url,
            women_only: false
          }]
        }
      }
    end

    context 'when outing is reserved for women' do
      before { outing.update!(reserved_female: true) }

      it 'includes women_only: true in variables' do
        vars = JSON.parse(mail['X-MJ-Vars'].value)
        expect(vars['outings'].first['women_only']).to eq true
      end
    end

    # The Mailjet template tests outing.address and outing.image_url: a missing
    # key (or a null value) makes Mailjet block the message ("error in template language")
    context 'when the outing has a video link' do
      before { outing.update!(event_url: 'https://meet.example.org/papotage') }

      it 'sends it as the address, with image_url as a string' do
        outing_vars = JSON.parse(mail['X-MJ-Vars'].value)['outings'].first

        expect(outing_vars['address']).to eq 'https://meet.example.org/papotage'
        expect(outing_vars['image_url']).to be_a(String)
      end
    end
  end

  describe '#welcome' do
    let(:mail) { MemberMailer.welcome(user) }
    let!(:outing) { create(:outing, :outing_class, online: true, title: 'JO 2024', event_url: 'Paris', sf_category: :welcome_entourage_local) }

    expect_mailjet_email do
      {
        from: %("Le Réseau Entourage" <contact@entourage.social>),
        template_id: 8166466,
        campaign_name: :welcome,
        variables: {
          outings_url: Entourage.share_url(:outings),
          outings: [{
            name: 'JO 2024',
            address: 'Paris',
            date: I18n.l(outing.metadata[:starts_at].to_date, format: :short),
            hour: outing.metadata[:starts_at].strftime('%Hh%M'),
            image_url: nil,
            url: outing.share_url
          }]
        }
      }
    end

    describe 'community customization' do
      it { expect(mail['X-MJ-TemplateID'].value).to eq '8166466' }
      it { expect(mail['X-Mailjet-Campaign'].value).to eq 'welcome' }
    end
  end

  describe '#unseen_video_day_5' do
    let!(:welcome_video) { create :resource, tag: :welcome, uuid_v2: 'evideo12345' }
    let(:mail) { MemberMailer.unseen_video_day_5(user) }

    expect_mailjet_email do
      {
        from: %("Le Réseau Entourage" <communaute@entourage.social>),
        template_id: 7995949,
        campaign_name: 'relance_video_j_5',
        variables: {
          video_url: welcome_video.share_url
        }
      }
    end

    context 'when welcome video does not exist' do
      before { welcome_video.destroy }
      it { expect(mail.message).to be_a ActionMailer::Base::NullMail }
    end
  end

  describe 'select default variables' do
    it do
      Timecop.freeze

      mail = MemberMailer.mailjet_email(
        to: user,
        template_id: 123,
        campaign_name: :foobar,
        variables: [
          :first_name,
          :login_link,
          entourage_title: 'foobaz'
        ]
      )

      expect_json_eq(
        mail['X-MJ-Vars'].value,
        default_variables.slice(:first_name, :login_link, :unsubscribe_url)
                         .merge(entourage_title: 'foobaz')
      )

    end
  end

  describe '#congratulations_new_badge' do
    let(:awarded_at) { Time.now }
    let(:mail) { MemberMailer.congratulations_new_badge(user, 'bienvenue', awarded_at) }

    expect_mailjet_email do
      auth_token = UserServices::UserAuthenticator.auth_token(user)
      {
        from: %("Le Réseau Entourage" <communaute@entourage.social>),
        template_id: 8099538,
        campaign_name: 'badge_congratulations',
        variables: {
          badge_image_url: UserBadge.image_url_for('bienvenue'),
          badge_nom: I18n.t('email.badge.bienvenue.nom'),
          badge_description: I18n.t('email.badge.bienvenue.description'),
          badge_date: I18n.l(awarded_at.to_date, format: :long, locale: user.lang),
          badges: "#{ENV['MOBILE_HOST']}/app/badges",
          deeplink_badges: "#{ENV['MOBILE_HOST']}/app/badges",
        }
      }
    end

    context 'when badge_tag is unknown' do
      let(:mail) { MemberMailer.congratulations_new_badge(user, 'unknown_tag', Time.now) }
      it { expect(mail.message).to be_a ActionMailer::Base::NullMail }
    end
  end

  describe '#first_steps_papotages_invitation' do
    let!(:papotage) { create(:outing, :outing_class, online: true, title: 'Papotage du mardi') }
    let(:mail) { MemberMailer.first_steps_papotages_invitation(user, [papotage]) }

    expect_mailjet_email do
      {
        from: %("Le Réseau Entourage" <communaute@entourage.social>),
        template_id: 8019081,
        campaign_name: 'first_steps_papotages_invitation',
        variables: {
          outings_url: Entourage.share_url(:outings),
          outings: [{
            name: 'Papotage du mardi',
            address: '',
            date: I18n.l(papotage.metadata[:starts_at].to_date, format: :short),
            hour: papotage.metadata[:starts_at].strftime('%Hh%M'),
            image_url: '',
            url: papotage.share_url,
            women_only: false
          }]
        }
      }
    end
  end

  describe 'group variables' do
    let(:event) { build :outing, title: 'lol', uuid_v2: 'e12345' }

    it do
      Timecop.freeze

      mail = MemberMailer.mailjet_email(
        to: user,
        template_id: 123,
        campaign_name: :foobar,
        variables: {
          event => [:event_title, :event_share_url]
        }
      )

      expect_json_eq(
        mail['X-MJ-Vars'].value,
        default_variables.merge(
          event_title: 'lol',
          event_share_url: 'https://app.entourage.social/actions/e12345'
        )
      )

    end
  end
end
