class CreateContentAlerts < ActiveRecord::Migration[7.1]
  def change
    # An alert about a new content (EN-9473, change add-new-content-alerts): a request or an offer of a person
    # and a content (offer, event, request) that may interest them. The journal of what is proposed to a
    # moderator, validated, rejected and sent; it holds no text. A pair is proposed once (unique index).
    create_table :content_alerts do |t|
      # the person told
      t.integer :user_id, null: false
      # their request or their offer
      t.integer :action_id, null: false
      # the content: an Entourage (offer, event or request)
      t.string :target_type, null: false, default: 'Entourage'
      t.integer :target_id, null: false
      # creation: the request is the most recent of the two; new_content: the content is
      t.string :kind, null: false
      t.float :similarity, null: false
      # proposed, approved, rejected, sent, skipped, expired
      t.string :status, null: false, default: 'proposed'
      # capped, ineligible, not_visible, closed, disabled, gone
      t.string :skipped_reason
      t.integer :reviewed_by_id
      t.datetime :reviewed_at
      t.datetime :sent_at
      t.timestamps
    end

    add_index :content_alerts, [:action_id, :target_type, :target_id], unique: true, name: 'index_content_alerts_on_pair'
    add_index :content_alerts, [:user_id, :sent_at], name: 'index_content_alerts_on_user_id_and_sent_at'
    add_index :content_alerts, [:status, :created_at], name: 'index_content_alerts_on_status_and_created_at'
  end
end
