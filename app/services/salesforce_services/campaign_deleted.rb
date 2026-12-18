module SalesforceServices
  # The outing's Campaign was deleted in Salesforce: its registrations are not sent, and the
  # Campaign is not created again. Emptying the outing's salesforce_id brings it back.
  class CampaignDeleted < SyncSkipped
    def initialize campaign_id:, outing_id:
      super(
        "Campaign #{campaign_id} supprimée dans Salesforce : l'inscription n'est pas envoyée. " \
        "Pour la recréer, vider le salesforce_id de l'événement #{outing_id}."
      )
    end
  end
end
