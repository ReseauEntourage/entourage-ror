# An alert about a content that may interest the author of a request or an offer (change add-new-content-alerts).
# A journal row: proposed by ContentAlerts::Proposer, validated by a moderator (or automatically), sent by
# ContentAlerts::Sender. It holds no text, only the link between the entraide and the content and the dates.
class ContentAlert < ApplicationRecord
  KINDS = %w[creation new_content].freeze
  STATUSES = %w[proposed approved rejected sent skipped expired].freeze
  SKIPPED_REASONS = %w[capped ineligible not_visible closed disabled gone].freeze
  TIME_ZONE = 'Europe/Paris'.freeze

  belongs_to :user
  belongs_to :action, class_name: 'Entourage', foreign_key: :action_id
  belongs_to :reviewer, class_name: 'User', foreign_key: :reviewed_by_id, optional: true

  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :skipped_reason, inclusion: { in: SKIPPED_REASONS }, allow_nil: true
  validates_presence_of :similarity

  STATUSES.each do |status|
    scope status.to_sym, -> { where(status: status) }
  end

  scope :sent_between, ->(from, to) { sent.where(sent_at: from...to) }

  # the content, whatever its type: the polymorphic name of an offer, an event or a request is Entourage
  def target_record
    Entourage.unscoped.find_by(id: target_id)
  end

  def creation?
    kind == 'creation'
  end

  # @return [Boolean] false when the alert was no longer waiting for a moderator
  def approve! by: nil, at: Time.current
    decide!('approved', by, at)
  end

  # @return [Boolean] false when the alert was no longer waiting for a moderator
  def reject! by: nil, at: Time.current
    decide!('rejected', by, at)
  end

  def skip! reason, at: Time.current
    update!(status: 'skipped', skipped_reason: reason, updated_at: at)
  end

  # The Paris calendar day and week of a time: the caps count in these.
  def self.day_range time
    day = time.in_time_zone(TIME_ZONE).beginning_of_day
    [day, day + 1.day]
  end

  def self.week_range time
    week = time.in_time_zone(TIME_ZONE).beginning_of_week(:monday)
    [week, week + 1.week]
  end

  private

  # one conditional update: two moderators cannot both decide the same alert
  def decide! status, by, at
    updated = self.class.where(id: id, status: 'proposed').update_all(status: status, reviewed_by_id: by&.id, reviewed_at: at, updated_at: at)
    reload
    updated == 1
  end
end
