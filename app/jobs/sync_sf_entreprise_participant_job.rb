require 'sidekiq/api'

class SyncSfEntrepriseParticipantJob
  include Sidekiq::Worker

  def perform sf_campaign_id, user_id
    user = User.find(user_id)

    return unless member_fields = SalesforceServices::CampaignMemberPerson.new(user).find_or_initialize_fields

    SalesforceServices::SfEntrepriseJoinRequest.new(
      sf_campaign_id: sf_campaign_id,
      member_fields: member_fields
    ).upsert
  end

  def self.perform_later sf_campaign_id, user_id
    perform_async(sf_campaign_id, user_id)
  end
end
