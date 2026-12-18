module SalesforceServices
  # Nothing was sent to Salesforce, on purpose, but someone should know why: SalesforceJob records
  # it for the supervision page (SalesforceSyncFailure) without failing.
  class SyncSkipped < StandardError; end
end
