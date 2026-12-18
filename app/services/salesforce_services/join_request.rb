module SalesforceServices
  class JoinRequest < Connect
    # statuses the CRM gives before a registration: the registration replaces them
    INVITATION_STATUSES = ["Envoyé", "À cibler"].freeze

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

      begin
        upsert_from_fields(
          interface.mapped_fields.merge(member_fields).merge({
            "CampaignId" => campaign_id,
            "Status" => status
          })
        )
      rescue Restforce::ErrorCode::DuplicateValue
        # "Déjà membre de campagne": the person is already in the campaign (invited by the CRM...)
        attach_to_member(campaign_id, member_fields, status) || raise
      end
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

    # The outing's Campaign, found by OutingId__c. An outing never synchronized gets one. An outing
    # already linked (salesforce_id) to a Campaign without OutingId__c uses it; when that Campaign
    # no longer exists, the CRM deleted it: it is not created again, and the registration is
    # reported on the supervision page (CampaignDeleted).
    def find_or_initialize_campaign_id
      return campaign_id if campaign_id
      return campaign_id! unless outing.salesforce_id.present?

      linked = linked_campaign
      raise CampaignDeleted.new(campaign_id: outing.salesforce_id, outing_id: outing.id) unless linked

      # the Campaign of another outing: a copy kept the salesforce_id of its original
      return campaign_id! if linked["OutingId__c"].present? && linked["OutingId__c"].to_i != outing.id

      linked["Id"]
    end

    def linked_campaign
      client.query("select Id, OutingId__c from Campaign where Id = '#{outing.salesforce_id}'").first
    end

    # links the registration to the person's existing CampaignMember. Its status changes from an
    # invitation status only: a status the CRM set afterwards (Participé, No Show...) stays.
    def attach_to_member campaign_id, member_fields, status
      field, person_id = member_fields.first
      external_id = interface.external_id_value

      return unless member = client.query(%(
        select Id, Status, #{external_id}
        from #{interface.table_name}
        where CampaignId = '#{campaign_id}' and #{field} = '#{person_id}'
      )).first

      # the member of another registration of the same person (another account): nothing to add
      return member["Id"] if member[external_id].present?

      fields = interface.mapped_fields.except("Status").merge(external_id => instance.id)
      fields["Status"] = status if INVITATION_STATUSES.include?(member["Status"])

      client.update!(interface.table_name, Id: member["Id"], **fields)

      member["Id"]
    end

    def campaign_id
      @campaign_id ||= SalesforceServices::Outing.new(outing).find_id
    end

    def campaign_id!
      SalesforceServices::Outing.new(outing).upsert
    end
  end
end
