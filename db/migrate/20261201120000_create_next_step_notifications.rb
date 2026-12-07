class CreateNextStepNotifications < ActiveRecord::Migration[7.1]
  def change
    # One row per weekly send of a suggestion (EN-9874, EN-9875): the email
    # digest, the push, or the weekly planning sent instead of the digest.
    create_table :next_step_notifications do |t|
      t.integer :user_id, null: false
      # email, push or planning
      t.string :channel, null: false
      # the Monday of the send, Paris time
      t.date :week_start, null: false
      # the announced hero; null for planning
      t.integer :next_step_id
      # copy of the announced target, kept even if the hero changes
      t.string :kind
      t.string :target_type
      t.integer :target_id
      t.jsonb :target_ids, null: false, default: []
      # effective segment and profile at the time of the send
      t.string :segment
      t.string :sub_segment
      t.string :segment_source
      t.string :profile
      # the "others" of the email, frozen in order: { kind, target_type, target_id, target_ids, title, subtitle }
      t.jsonb :others, null: false, default: []
      t.datetime :sent_at
      t.datetime :failed_at
      t.text :error
      # first opening of an email (Mailjet webhook); never for a push
      t.datetime :opened_at
      t.timestamps
    end

    add_index :next_step_notifications, [:user_id, :channel, :week_start], unique: true, name: 'index_next_step_notifications_on_user_channel_week'
    add_index :next_step_notifications, [:week_start, :channel], name: 'index_next_step_notifications_on_week_start_and_channel'
    add_index :next_step_notifications, :next_step_id, name: 'index_next_step_notifications_on_next_step_id'
  end
end
