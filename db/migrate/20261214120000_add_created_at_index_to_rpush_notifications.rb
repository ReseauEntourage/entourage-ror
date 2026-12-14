class AddCreatedAtIndexToRpushNotifications < ActiveRecord::Migration[7.1]
  disable_ddl_transaction!

  INDEX_NAME = 'index_rpush_notifications_on_created_at'

  # rpush_notifications is maintained by the rpush gem and is big. Its only index
  # is partial (not delivered and not failed), so the supervision page of the push
  # notifications (Supervision::PushDashboard) could only bound a time window by
  # a binary search on the primary key. A btree on created_at (monotonic: it only
  # grows on its right edge) lets it filter on the date directly.
  #
  # The gem never reads the indexes of its table and its migrations only add
  # columns: this index, under its own name, is not touched by them. Do NOT touch
  # index_rpush_notifications_multi, the gem polls through it.
  #
  # On a big table, build it by hand before the deployment, off-peak, outside of
  # the release phase (it takes a while, and the release command has its own
  # statement_timeout):
  #
  #   SET statement_timeout = 0;
  #   CREATE INDEX CONCURRENTLY IF NOT EXISTS index_rpush_notifications_on_created_at
  #     ON rpush_notifications (created_at);
  #
  # then check it is valid (indisvalid = true in pg_index). This migration then
  # finds it and does nothing.
  def up
    # a previously interrupted CONCURRENTLY build leaves an INVALID index behind
    # under this name, which IF NOT EXISTS would take for a good one. A valid one
    # (built by hand) must stay.
    execute "DROP INDEX CONCURRENTLY IF EXISTS #{INDEX_NAME}" if invalid_index?

    with_extended_statement_timeout do
      add_index :rpush_notifications, :created_at, algorithm: :concurrently, name: INDEX_NAME, if_not_exists: true
    end
  end

  def down
    with_extended_statement_timeout do
      remove_index :rpush_notifications, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
    end
  end

  private

  def invalid_index?
    select_value(<<~SQL.squish).present?
      SELECT 1 FROM pg_index
      WHERE indexrelid = to_regclass(#{connection.quote(INDEX_NAME)}) AND NOT indisvalid
    SQL
  end

  # building concurrently waits for running transactions and scans the table twice,
  # which can exceed the connection's statement_timeout (2s by default, 90s during
  # the Heroku release phase - see Procfile). Capture and restore the exact previous
  # value.
  def with_extended_statement_timeout
    previous_timeout = execute('SHOW statement_timeout').first['statement_timeout']
    execute "SET statement_timeout = '15min'"
    yield
  ensure
    execute "SET statement_timeout = #{connection.quote(previous_timeout)}"
  end
end
