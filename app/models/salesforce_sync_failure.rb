# The records whose last Salesforce synchronization failed, and why. Written by
# SalesforceJob, read by the super admin supervision page (see
# Supervision::SalesforceDashboard). A row disappears when the record is synchronized again.
class SalesforceSyncFailure < ApplicationRecord
  MESSAGE_LIMIT = 1_000

  validates :record_type, :record_id, :first_failed_at, :last_failed_at, presence: true

  scope :recent, -> { order(last_failed_at: :desc) }

  # Never raises: recording a failure must not hide the failure itself.
  def self.record!(record_type, record_id, verb, error)
    now = Time.zone.now
    attempts = 0

    begin
      failure = find_or_initialize_by(record_type: record_type.to_s, record_id: record_id)
      failure.assign_attributes(
        verb: verb.to_s,
        error_class: error.class.name,
        error_message: error.message.to_s.truncate(MESSAGE_LIMIT),
        failures_count: failure.new_record? ? 1 : failure.failures_count + 1,
        first_failed_at: failure.first_failed_at || now,
        last_failed_at: now
      )
      failure.save!
    rescue ActiveRecord::RecordNotUnique
      retry if (attempts += 1) < 2
    end
  rescue StandardError => e
    Rails.logger.warn "type=salesforce_sync_failure.record_failed error=#{e.class}"
  end

  def self.resolve(record_type, record_id)
    where(record_type: record_type.to_s, record_id: record_id).delete_all
  rescue StandardError => e
    Rails.logger.warn "type=salesforce_sync_failure.resolve_failed error=#{e.class}"
  end

  # The error without what varies from a record to another (ids, numbers), so that the
  # same cause is counted once.
  def reason
    first_line = error_message.to_s.lines.first.to_s.strip
    first_line.gsub(/\b[a-zA-Z0-9]{15,18}\b/, '…').gsub(/\d+/, '#').truncate(160)
  end
end
