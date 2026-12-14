class TranslationObserver < ActiveRecord::Observer
  observe :chat_message, :entourage, :neighborhood

  def after_commit record
    # A chat message is always handed to the job, even when the translations are disabled: its notification is
    # triggered by the creation of its Translation row, which the job saves in all cases.
    return if Translation.disable_on_write? && !record.is_a?(ChatMessage)

    return if record.is_a?(Entourage) && record.conversation?
    return unless record.persisted?
    return unless relevant_change?(record)

    return action(:create, record) if commit_is?(record, [:create])
    return action(:update, record) if commit_is?(record, [:update])
  end

  # @param verb :create, :update
  def action(verb, record)
    TranslatorJob.perform_later(record.class.name, record.id)
  end

  private

  def commit_is? record, actions
    record.send(:transaction_include_any_action?, actions)
  end

  def relevant_change? record
    return true if record.previous_changes.key?('id')

    (record.previous_changes.keys.map(&:to_s) & record.translation_keys.map(&:to_s)).any?
  end
end
