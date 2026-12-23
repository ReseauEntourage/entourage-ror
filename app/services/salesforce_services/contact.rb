module SalesforceServices
  class Contact < Connect
    def initialize instance
      super(
        interface: ContactTableInterface.new(instance: instance),
        instance: instance
      )
    end

    def find_id
      return unless instance.validated?

      super
    end

    def find_by_external_id
      client.query(%(
        select Id
        from #{interface.table_name}
        where #{PersonLookup.where_clause(interface.table_name, instance)}
      )).first
    end

    # creates the contact with the LOCAL casquette and network only, as nothing exists yet to keep.
    # Known gap: when PersonLookup misses an existing contact, the upsert on ID_externe__c still
    # replaces its casquettes and networks (see design.md of preserve-salesforce-contact-casquettes).
    def upsert
      find_id || super
    end

    # updates the contact without erasing the casquettes and networks set by other systems
    def update
      return unless id = find_id

      client.update(interface.table_name, Id: id, **interface.mapped_fields.merge(merged_multipicklists(id)))
    end

    private

    def merged_multipicklists id
      current = client.query(%(
        select Casquettes_r_les__c, Reseaux__c
        from #{interface.table_name}
        where Id = '#{id}'
      )).first || {}

      {
        'Casquettes_r_les__c' => ContactTableInterface.merge_casquettes(current['Casquettes_r_les__c'], interface.mapping.casquette),
        'Reseaux__c' => ContactTableInterface.merge_reseaux(current['Reseaux__c']),
      }
    end
  end
end
