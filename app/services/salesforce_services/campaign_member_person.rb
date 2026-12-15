module SalesforceServices
  # The person a CampaignMember points to: the user's Contact or, when they only have a Lead,
  # that Lead. A Contact is never created next to a Lead, as in SalesforceServices::User#upsert:
  # Salesforce refuses it (DUPLICATES_DETECTED, Standard_Contact_Duplicate_Rule).
  class CampaignMemberPerson
    def initialize user
      @user = user
    end

    # { "ContactId" => id } or { "LeadId" => id }, to merge into the CampaignMember fields;
    # creates the Contact when the user has neither. nil for a deleted account: its personal
    # data is anonymized and must not reach Salesforce.
    def find_or_initialize_fields
      return if @user.deleted?
      return { "ContactId" => contact_id } if contact_id.present?
      return { "LeadId" => lead_id } if lead_id.present?
      return unless created_contact_id = Contact.new(@user).upsert

      { "ContactId" => created_contact_id }
    end

    private

    def contact_id
      @contact_id ||= Contact.new(@user).find_id
    end

    def lead_id
      @lead_id ||= Lead.new(@user).find_id
    end
  end
end
