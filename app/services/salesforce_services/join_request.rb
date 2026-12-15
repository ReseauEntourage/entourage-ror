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

    # The campaign member is the user's Contact or, when they only have a Lead, that Lead.
    # A Contact is never created next to a Lead, as in SalesforceServices::User#upsert:
    # Salesforce refuses it (DUPLICATES_DETECTED, Standard_Contact_Duplicate_Rule).
    def find_or_initialize_member_fields
      return { "ContactId" => contact_id } if contact_id.present?
      return { "LeadId" => lead_id } if lead_id.present?
      return unless created_contact_id = contact_id!

      { "ContactId" => created_contact_id }
    end

    def contact_id
      @contact_id ||= SalesforceServices::Contact.new(user).find_id
    end

    def contact_id!
      Contact.new(user).upsert
    end

    def lead_id
      @lead_id ||= SalesforceServices::Lead.new(user).find_id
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
