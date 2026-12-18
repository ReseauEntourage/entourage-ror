require 'sidekiq/api'

class SalesforceJob
  include Sidekiq::Worker

  sidekiq_options(
    retry: false,
    queue: :salesforce,
    lock: :until_executed,
    lock_args: ->(args) { args }
  )

  def perform(class_name, id, verb)
    instance = class_name.constantize.find(id)

    synchronize(instance, verb)

    SalesforceSyncFailure.resolve(class_name, id)
  rescue ActiveRecord::RecordNotFound
    raise # nothing left to synchronize, nothing to report
  rescue SalesforceServices::SyncSkipped => e
    # nothing sent on purpose (a Campaign deleted in Salesforce...): shown on the supervision page,
    # but the job did what it had to
    SalesforceSyncFailure.record!(class_name, id, verb, e)
  rescue StandardError => e
    # the job never retries: keep what failed and why, for the supervision page
    SalesforceSyncFailure.record!(class_name, id, verb, e)
    raise
  end

  def synchronize(instance, verb)
    return perform_destroy(instance) if verb == 'destroy'
    return perform_upsert(instance) if ['create', 'upsert'].include?(verb)

    perform_default(instance, verb)
  end

  def perform_destroy instance
    instance.sf.destroy
  end

  def perform_upsert instance
    instance.sf.upsert
  end

  def perform_default instance, verb
    instance.sf.send(verb)
  end

  # ActiveJob interface
  def self.perform_later(instance, verb)
    perform_async(instance.class.name, instance.id, verb.to_s)
  end
end
