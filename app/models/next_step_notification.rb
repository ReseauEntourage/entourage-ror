# A weekly send about a user's suggestion (EN-9874, EN-9875): the email digest,
# the push, or the weekly planning sent instead of the digest. The unique index
# on (user_id, channel, week_start) caps each channel at one send per week: a
# row is reserved before sending, so a job run twice sends nothing twice.
#
# @see NextStepNotificationJob for the order of operations
class NextStepNotification < ApplicationRecord
  CHANNELS = %w[email push planning].freeze
  TIME_ZONE = 'Europe/Paris'.freeze

  belongs_to :user
  belongs_to :next_step, optional: true

  validates :channel, inclusion: { in: CHANNELS }
  validates_presence_of :week_start

  scope :sent, -> { where.not(sent_at: nil) }

  # The Monday of the week of the given time, Paris time.
  # @return [Date]
  def self.week_start_for time
    time.in_time_zone(TIME_ZONE).to_date.beginning_of_week(:monday)
  end

  def sent?
    sent_at.present?
  end
end
