# The unsubscribe category of the weekly suggestion digest (EN-9874), separate
# from "default" (the weekly planning): unsubscribing from one keeps the other.
# Whoever is unsubscribed from "default" is unsubscribed from the digest too, so
# that no one who left every email gets a new one. Same model as
# 20190402132655_create_digest_emails.rb, in SQL, and safe to run twice.
class CreateNextStepDigestEmailCategory < ActiveRecord::Migration[7.1]
  NAME = 'next_step_digest'.freeze
  DESCRIPTION = 'suggestion de la semaine'.freeze

  def up
    execute(<<~SQL)
      INSERT INTO email_categories (name, description)
      VALUES (#{quote(NAME)}, #{quote(DESCRIPTION)})
      ON CONFLICT (name) DO NOTHING
    SQL

    execute(<<~SQL)
      INSERT INTO email_preferences (user_id, email_category_id, subscribed, subscription_changed_at)
      SELECT unsubscribed.user_id, digest.id, false, unsubscribed.subscription_changed_at
      FROM email_preferences unsubscribed
      JOIN email_categories default_category ON default_category.id = unsubscribed.email_category_id AND default_category.name = 'default'
      CROSS JOIN email_categories digest
      WHERE digest.name = #{quote(NAME)} AND unsubscribed.subscribed = false
      ON CONFLICT (user_id, email_category_id) DO NOTHING
    SQL
  end

  def down
    execute(<<~SQL)
      DELETE FROM email_preferences
      WHERE email_category_id IN (SELECT id FROM email_categories WHERE name = #{quote(NAME)})
    SQL

    execute("DELETE FROM email_categories WHERE name = #{quote(NAME)}")
  end

  private

  def quote value
    connection.quote(value)
  end
end
