class CreateSalesforceSyncFailures < ActiveRecord::Migration[7.1]
  def change
    # One row per record whose last Salesforce synchronization failed (SalesforceJob never
    # retries, so a failure was otherwise only visible in the logs). The row is deleted as
    # soon as a later synchronization of the record succeeds: the table lists what is
    # still not synchronized, it is not a history.
    create_table :salesforce_sync_failures do |t|
      t.string :record_type, null: false
      t.integer :record_id, null: false
      t.string :verb
      t.string :error_class
      t.text :error_message
      t.integer :failures_count, null: false, default: 1
      t.datetime :first_failed_at, null: false
      t.datetime :last_failed_at, null: false

      t.index [:record_type, :record_id], unique: true
      t.index :last_failed_at
    end
  end
end
