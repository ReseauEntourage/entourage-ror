module SalesforceServices
  class ContactTableInterface < TableInterface
    TABLE_NAME = 'Contact'

    INSTANCE_MAPPING = {
      first_name: 'FirstName',
      last_name: 'LastName',
      email: 'Email',
      phone: 'Phone',
      phone_el: 'Phone_EL__c',
      record_type_id: 'RecordTypeId',
      antenne: 'Antenne__c',
      reseau: 'Reseaux__c',
      casquette: 'Casquettes_r_les__c',
      postal_code: 'MailingPostalCode',
      gender: 'Genre__c',
      birthdate: 'Birthdate',
      birthdate_copy: 'Date_de_naissance__c',
      discovery_source: 'Comment_nous_avez_vous_connu__c',
      sf_campaign_id: 'Campagne_source__c',
    }

    CASQUETTES_MAPPING = {
      ambassador: 'ENT Ambassadeur',
      default: "ENT User de l'app",
    }

    RESEAU = 'Entourage'

    # Casquettes_r_les__c and Reseaux__c are multi-picklists shared with other systems
    # (iRaiser donations, Entourage Pro...): LOCAL only manages its own values and keeps the others.
    class << self
      # keeps every casquette LOCAL does not own, and sets the current LOCAL casquette once
      def merge_casquettes current_value, local_casquette
        values = parse_multipicklist(current_value) - CASQUETTES_MAPPING.values

        join_multipicklist(values + [local_casquette])
      end

      # keeps every network and adds the LOCAL one when missing
      def merge_reseaux current_value
        join_multipicklist(parse_multipicklist(current_value) + [RESEAU])
      end

      def parse_multipicklist value
        value.to_s.split(';').map(&:strip).reject(&:blank?)
      end

      def join_multipicklist values
        values.compact.uniq.join(';')
      end
    end

    GENDER_MAPPING = {
      female: "Femme",
      male: "Homme",
      secret: "Secret",
    }

    DISCOVERY_SOURCE_MAPPING = {
      panel: "Affichage (panneaux, métro)",
      newspaper: "Un article dans la presse, une newsletter",
      word_of_mouth: "Le bouche à oreille",
      association: "Association / travailleur social",
      entreprise: "Mon entreprise",
      television: "Télévision / radio",
      social: "Autres réseaux (facebook, twitter, instagram...)",
      social_event: "Evénement salon",
    }

    def initialize instance:
      super(table_name: TABLE_NAME, instance: instance)
    end

    def external_id_key
      :phone
    end

    def external_id_value
      'ID_externe__c'
    end

    def mapping
      @mapping ||= MappingStruct.new(contact: instance)
    end

    def instance_mapping
      INSTANCE_MAPPING
    end

    MappingStruct = Struct.new(:contact) do
      attr_accessor :contact

      def initialize(contact: nil)
        @contact = contact
      end

      def method_missing(method_name, *args, &block)
        if contact.respond_to?(method_name)
          contact.public_send(method_name, *args, &block)
        else
          raise NoMethodError, "Undefined method `#{method_name}` for #{self.class.name} and #{contact.class.name}"
        end
      end

      def respond_to_missing?(method_name, include_private = false)
        contact.respond_to?(method_name, include_private) || super
      end

      # id
      def id
        contact.id
      end

      def external_id
        contact.id
      end

      # fields
      def first_name
        contact.first_name
      end

      def last_name
        contact.last_name
      end

      def email
        contact.email
      end

      def phone
        contact.phone
      end

      def phone_el
        contact.phone
      end

      def record_type_id
        return unless record_type = SalesforceServices::RecordType.find_for_user(contact)

        record_type.salesforce_id
      end

      def antenne
        contact.sf.from_address_to_antenne
      end

      def reseau
        RESEAU
      end

      def casquette
        contact.ambassador? ? CASQUETTES_MAPPING[:ambassador] : CASQUETTES_MAPPING[:default]
      end

      def postal_code
        contact.postal_code
      end

      def gender
        return unless contact.gender.present?
        return unless GENDER_MAPPING.has_key?(key = contact.gender.to_sym)

        GENDER_MAPPING[key]
      end

      # an empty birthdate is stored as "": Salesforce cannot read it as a date (JSON_PARSER_ERROR)
      def birthdate
        contact.birthdate.presence
      end

      def birthdate_copy
        contact.birthdate.presence
      end

      def discovery_source
        return unless contact.discovery_source.present?
        return unless DISCOVERY_SOURCE_MAPPING.has_key?(key = contact.discovery_source.to_sym)

        DISCOVERY_SOURCE_MAPPING[key]
      end

      def sf_campaign_id
        contact.sf_campaign_id
      end
    end
  end
end
