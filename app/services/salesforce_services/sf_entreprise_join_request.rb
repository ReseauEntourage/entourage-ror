module SalesforceServices
  class SfEntrepriseJoinRequest < Connect
    attr_accessor :user, :outing

    # member_fields: { "ContactId" => id } or { "LeadId" => id }, see CampaignMemberPerson
    def initialize sf_campaign_id:, member_fields:
      @sf_campaign_id = sf_campaign_id
      @member_fields = member_fields
    end

    def upsert
      upsert_from_fields(@member_fields.merge({
        "CampaignId" => @sf_campaign_id,
        "Status" => "Participé",
        "Droit_l_image__c" => true,
      }))
    rescue Restforce::ErrorCode::DuplicateValue
      # "Déjà membre de campagne": the user is already registered to this campaign
      nil
    end

    def interface
      @interface ||= OpenStruct.new(
        table_name: "CampaignMember",
        external_id_key: :id,
        external_id_value: "JoinRequestId__c",
        mapped_fields: {}
      )
    end
  end
end
