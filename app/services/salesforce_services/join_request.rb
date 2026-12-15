module SalesforceServices
  class JoinRequest < Connect
    attr_accessor :user, :outing

    def initialize instance
      raise ArgumentError.new("joinable should be a outing") unless instance.outing?

      @user = instance.user
      @outing = ::Outing.find(instance.joinable_id)

      super(
        interface: JoinRequestTableInterface.new(instance: instance),
        instance: instance
      )
    end

    def is_synchable?
      @outing.sf.is_synchable?
    end

    def upsert
      return unless member_fields = find_or_initialize_member_fields
      return unless campaign_id = find_or_initialize_campaign_id

      status = "Inscrit"
      status = "Participé" if instance.participate_at.present?
      status = "A annulé" if instance.cancelled?
      # "hidden" status is not configurable for outing join_requests

      upsert_from_fields(
        interface.mapped_fields.merge(member_fields).merge({
          "CampaignId" => campaign_id,
          "Status" => status
        })
      )
    end

    def destroy
      return unless id = find_id

      client.update(interface.table_name, Id: id, Status: "A annulé")
    end

    def updatable_fields
      [:status, :participate_at]
    end

    private

    def find_or_initialize_member_fields
      CampaignMemberPerson.new(user).find_or_initialize_fields
    end

    def find_or_initialize_campaign_id
      campaign_id || campaign_id!
    end

    def campaign_id
      @campaign_id ||= SalesforceServices::Outing.new(outing).find_id
    end

    def campaign_id!
      SalesforceServices::Outing.new(outing).upsert
    end
  end
end
