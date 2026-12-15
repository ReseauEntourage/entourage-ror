module SalesforceServices
  # The SOQL clauses that find a user in the Contact or Lead table: by their personal phone
  # fields, in the usual French formats, and by email. Salesforce duplicate rules find people
  # that a stricter lookup (one field, one format) misses, and then refuse to create them again.
  # Home and other phones are left out: a household shares them.
  module PersonLookup
    PHONE_FIELDS = {
      'Contact' => %w[Phone MobilePhone FormattedPhone__c],
      'Lead' => %w[Phone MobilePhone]
    }.freeze

    # when the table description cannot be read: the fields searched before
    FALLBACK_PHONE_FIELDS = {
      'Contact' => %w[Phone FormattedPhone__c],
      'Lead' => %w[Phone]
    }.freeze

    module_function

    def where_clause table_name, user
      phones = phone_variants(user.phone).map { |phone| quote(phone) }.join(', ')
      clauses = phone_fields(table_name).map { |field| "#{field} IN (#{phones})" }
      clauses << "Email = #{quote(user.email.downcase)}" if user.email.present?

      clauses.join(' OR ')
    end

    # +33612345678 => +33612345678, 0612345678, 06 12 34 56 78, +33 6 12 34 56 78
    def phone_variants phone
      return [phone.to_s] unless phone.to_s.match?(/\A\+33\d{9}\z/)

      national = "0#{phone[3..]}"

      [phone, national, national.scan(/../).join(' '), "+33 #{phone[3]} #{phone[4..].scan(/../).join(' ')}"]
    end

    def phone_fields table_name
      existing = TableInterface.fields(table_name).map { |field| field[:name] }
      fields = PHONE_FIELDS.fetch(table_name) & existing

      fields.any? ? fields : FALLBACK_PHONE_FIELDS.fetch(table_name)
    end

    def quote value
      "'#{value.to_s.gsub('\\') { '\\\\' }.gsub("'") { "\\'" }}'"
    end
  end
end
