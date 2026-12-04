module Onboarding
  # One-off catch-up for the invitations that Mailjet blocked because of a template
  # error (see the emails dashboard): the members were handed over to Mailjet, so
  # they have an EmailDelivery row, and these campaigns are deliver_only_once:
  # they would never be sent again by the usual tasks (the j7 selection only reads
  # the members who signed in 7 days ago, the first steps invitation is triggered
  # by an event).
  #
  # For every member with a delivery of the campaign in the given period:
  #   - skipped when the journey is removed or expired (MAX_DURATION, inactivity),
  #     when the step is skipped or already done, when the account is deleted, or
  #     when the member has a delivery of the campaign outside the period;
  #   - otherwise the deliveries of the period are parked under the campaign
  #     "<campaign>_blocked" (so that deliver_only_once lets the email through, and
  #     the history is kept), the email is sent, and the deliveries are put back
  #     when nothing was sent (no upcoming event, unsubscribed member...) or when
  #     the sending failed.
  #
  # Nothing is sent unless dry_run is false. Only counters are reported.
  class BlockedInvitationsResender
    PARKED_SUFFIX = '_blocked'.freeze

    CAMPAIGNS = {
      'papotages_invitation_j7' => {
        step: 'papotages',
        deliver: ->(user) { MemberMailer.papotages_invitation_j7(user).deliver_now }
      },
      'first_steps_invitation' => {
        step: 'webinar_or_first_steps',
        deliver: ->(user) { MemberMailer.first_steps_invitation(user).deliver_now }
      }
    }.freeze

    Report = Struct.new(
      :candidates, :skipped, :resendable, :resent, :not_sent, :errors,
      keyword_init: true
    )

    # @param campaign [String] one of CAMPAIGNS
    # @param since [Time] start of the blocked period (included)
    # @param before [Time] end of the blocked period (excluded): the deployment of the fix
    # @param dry_run [Boolean] only count, send nothing and change nothing
    # @param now [Time] reference time of the journeys, injectable for the tests
    def initialize(campaign:, since:, before:, dry_run: true, now: Time.zone.now)
      @config = CAMPAIGNS.fetch(campaign) { raise ArgumentError, "unknown campaign #{campaign.inspect}" }
      raise ArgumentError, 'since must be before before' unless since < before

      @campaign = campaign
      @since = since
      @before = before
      @dry_run = dry_run
      @now = now
    end

    def call
      report = Report.new(candidates: 0, skipped: Hash.new(0), resendable: 0, resent: 0, not_sent: 0, errors: 0)

      deliveries_by_user.each do |user_id, delivery_ids|
        report.candidates += 1

        user = User.find_by(id: user_id)
        reason = skip_reason(user, delivery_ids)
        next report.skipped[reason] += 1 if reason

        report.resendable += 1
        next if @dry_run

        resend(user, delivery_ids, report)
      end

      report
    end

    private

    # { user_id => [delivery ids of the period] }
    def deliveries_by_user
      EmailDelivery.for_campaign(@campaign)
        .where(sent_at: @since...@before)
        .order(:user_id, :id)
        .pluck(:user_id, :id)
        .group_by(&:first)
        .transform_values { |pairs| pairs.map(&:last) }
    end

    def skip_reason(user, delivery_ids)
      return :no_user if user.nil? || user.deleted? || user.email.blank?
      return :other_delivery if EmailDelivery.for_campaign(@campaign).where(user_id: user.id).where.not(id: delivery_ids).exists?

      journey = Onboarding::Journey.new(user, now: @now)
      return :journey_closed unless journey.reminders_allowed?(@config[:step])
      return :step_done if journey.done?(@config[:step])

      nil
    end

    def resend(user, delivery_ids, report)
      original = EmailCampaign.find_or_create_by!(name: @campaign)
      parked = EmailCampaign.find_or_create_by!(name: "#{@campaign}#{PARKED_SUFFIX}")

      EmailDelivery.where(id: delivery_ids).update_all(email_campaign_id: parked.id)
      begin
        @config[:deliver].call(user)
      rescue StandardError => e
        Rails.logger.warn "type=blocked_invitations_resender.failed campaign=#{@campaign} error=#{e.class}"
        report.errors += 1
        return put_back(delivery_ids, original)
      end

      if original.deliveries.exists?(user_id: user.id)
        report.resent += 1
      else
        report.not_sent += 1
        put_back(delivery_ids, original)
      end
    end

    def put_back(delivery_ids, campaign)
      EmailDelivery.where(id: delivery_ids).update_all(email_campaign_id: campaign.id)
    end
  end
end
