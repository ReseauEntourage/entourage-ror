module SalesforceServices
  # The person a CampaignMember points to: the user's Contact or, when they only have a Lead,
  # that Lead. A Contact is never created next to a Lead, as in SalesforceServices::User#upsert:
  # Salesforce refuses it (DUPLICATES_DETECTED, Standard_Contact_Duplicate_Rule).
  class CampaignMemberPerson
    DUPLICATE_ENTITIES = { "Contact" => "ContactId", "Lead" => "LeadId" }.freeze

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

      created_fields
    end

    private

    def contact_id
      @contact_id ||= Contact.new(@user).find_id
    end

    def lead_id
      @lead_id ||= Lead.new(@user).find_id
    end

    def created_fields
      return unless created_contact_id = Contact.new(@user).upsert

      { "ContactId" => created_contact_id }
    rescue Restforce::ErrorCode::DuplicatesDetected => e
      # Salesforce found the person under another phone or email: use the record it names
      duplicate_fields(e) || raise
    end

    # the record of the duplicate rule response, when there is exactly one
    def duplicate_fields error
      body = Array.wrap(error.response.try(:[], :body)).first
      records = Array.wrap(body.try(:dig, "duplicateResult", "matchResults")).flat_map do |result|
        next [] unless field = DUPLICATE_ENTITIES[result["entityType"]]

        Array.wrap(result["matchRecords"]).map { |match| [field, match.dig("record", "Id")] }
      end.select(&:last).uniq

      return unless records.one?

      records.to_h
    end
  end
end
