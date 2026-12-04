require 'rails_helper'

describe Onboarding::BlockedInvitationsResender do
  let(:now) { Time.zone.parse('2026-12-05 10:00:00') }
  let(:since) { Time.zone.parse('2026-11-07 00:00:00') }
  let(:before_fix) { Time.zone.parse('2026-12-05 08:00:00') }
  let(:campaign_name) { 'papotages_invitation_j7' }
  let(:dry_run) { false }

  # the suite resets Timecop before each example: freeze in a before
  before { Timecop.freeze(now) }

  subject(:report) do
    described_class.new(campaign: campaign_name, since: since, before: before_fix, dry_run: dry_run, now: now).call
  end

  let!(:papotage) { create(:outing, :outing_class, online: true, title: 'Papotage solidaire') }
  let(:campaign) { EmailCampaign.find_or_create_by!(name: campaign_name) }

  def blocked_delivery(user, sent_at: Time.zone.parse('2026-12-01 12:00:00'))
    EmailDelivery.create!(user_id: user.id, email_campaign_id: campaign.id, sent_at: sent_at)
  end

  def campaign_names(user)
    EmailDelivery.where(user_id: user.id).joins(:campaign).pluck('email_campaigns.name').sort
  end

  let!(:member) { create(:public_user, first_sign_in_at: now - 8.days) }
  let!(:delivery) { blocked_delivery(member) }

  context 'when a member was blocked in the period and her journey is running' do
    it 'sends the invitation again' do
      expect { report }.to change { ActionMailer::Base.deliveries.count }.by(1)

      expect(ActionMailer::Base.deliveries.last['X-Mailjet-Campaign'].value).to eq campaign_name
      expect(report).to have_attributes(candidates: 1, resendable: 1, resent: 1, not_sent: 0, errors: 0)
      expect(report.skipped).to be_empty
    end

    it 'keeps the history of the blocked delivery, and the member can not be sent it twice' do
      report

      expect(campaign_names(member)).to eq [campaign_name, "#{campaign_name}_blocked"]
      expect(EmailDelivery.find(delivery.id).campaign.name).to eq "#{campaign_name}_blocked"

      expect { described_class.new(campaign: campaign_name, since: since, before: before_fix, dry_run: false, now: now).call }
        .not_to change { ActionMailer::Base.deliveries.count }
    end
  end

  context 'when it is a dry run' do
    let(:dry_run) { true }

    it 'only counts' do
      expect { report }.not_to change { ActionMailer::Base.deliveries.count }

      expect(report).to have_attributes(candidates: 1, resendable: 1, resent: 0)
      expect(campaign_names(member)).to eq [campaign_name]
    end
  end

  context 'when the deliveries are outside the period' do
    let!(:before_period) { create(:public_user, first_sign_in_at: now - 8.days).tap { |u| blocked_delivery(u, sent_at: since - 1.second) } }
    let!(:after_fix) { create(:public_user, first_sign_in_at: now - 8.days).tap { |u| blocked_delivery(u, sent_at: before_fix) } }

    it 'does not touch them' do
      expect { report }.to change { ActionMailer::Base.deliveries.count }.by(1)

      expect(report.candidates).to eq 1
      expect(campaign_names(before_period)).to eq [campaign_name]
      expect(campaign_names(after_fix)).to eq [campaign_name]
    end
  end

  describe 'members that are skipped' do
    def skipped_reasons
      report.skipped.to_h
    end

    it 'skips a member whose journey has expired' do
      member.update!(first_sign_in_at: now - 40.days)

      expect { report }.not_to change { ActionMailer::Base.deliveries.count }
      expect(skipped_reasons).to eq(journey_closed: 1)
      expect(campaign_names(member)).to eq [campaign_name]
    end

    it 'skips a member who skipped the step' do
      Event.track('onboarding.outing.papotages_skipped', user_id: member.id, at: now - 2.days)

      expect { report }.not_to change { ActionMailer::Base.deliveries.count }
      expect(skipped_reasons).to eq(journey_closed: 1)
    end

    it 'skips a member who joined an event since' do
      Event.track(Onboarding::Journey::FIRST_EVENT, user_id: member.id, at: now - 2.days, properties: { outing_type: 'papotages' })

      expect { report }.not_to change { ActionMailer::Base.deliveries.count }
      expect(skipped_reasons).to eq(step_done: 1)
    end

    it 'skips a member who has another delivery of the campaign' do
      blocked_delivery(member, sent_at: since - 10.days)

      expect { report }.not_to change { ActionMailer::Base.deliveries.count }
      expect(skipped_reasons).to eq(other_delivery: 1)
    end

    it 'skips a deleted member' do
      member.update_column(:deleted, true)

      expect { report }.not_to change { ActionMailer::Base.deliveries.count }
      expect(skipped_reasons).to eq(no_user: 1)
    end
  end

  context 'when nothing can be sent to the member (no upcoming event)' do
    before { papotage.update_column(:metadata, papotage.metadata.merge(starts_at: now - 2.days, ends_at: now - 2.days + 1.hour)) }

    it 'puts the delivery back, so that nothing is lost' do
      expect { report }.not_to change { ActionMailer::Base.deliveries.count }

      expect(report).to have_attributes(resendable: 1, resent: 0, not_sent: 1)
      expect(campaign_names(member)).to eq [campaign_name]
    end
  end

  context 'when the sending fails' do
    let!(:other) { create(:public_user, first_sign_in_at: now - 6.days).tap { |u| blocked_delivery(u) } }

    before do
      calls = 0
      allow(MemberMailer).to receive(:papotages_invitation_j7).and_wrap_original do |original, user|
        calls += 1
        raise 'Mailjet is down' if calls == 1

        original.call(user)
      end
    end

    it 'puts the delivery back and goes on with the next member' do
      expect { report }.to change { ActionMailer::Base.deliveries.count }.by(1)

      expect(report).to have_attributes(candidates: 2, resent: 1, errors: 1)
      expect(EmailDelivery.for_campaign(campaign_name).count).to eq 2
      expect(EmailDelivery.for_campaign("#{campaign_name}_blocked").count).to eq 1
    end
  end

  context 'with the first steps invitation' do
    let(:campaign_name) { 'first_steps_invitation' }
    let!(:first_steps) { create(:outing, :outing_class, online: true, title: 'Session premiers pas', sf_category: :welcome_entourage_local) }

    it 'sends it again' do
      expect { report }.to change { ActionMailer::Base.deliveries.count }.by(1)

      expect(ActionMailer::Base.deliveries.last['X-Mailjet-Campaign'].value).to eq 'first_steps_invitation'
      expect(report).to have_attributes(resent: 1)
    end
  end

  describe 'arguments' do
    it 'refuses an unknown campaign' do
      expect { described_class.new(campaign: 'welcome', since: since, before: before_fix) }.to raise_error(ArgumentError, /unknown campaign/)
    end

    it 'refuses an empty period' do
      expect { described_class.new(campaign: campaign_name, since: before_fix, before: since) }.to raise_error(ArgumentError, /since must be before/)
    end
  end
end
