module NextSteps
  # The weekly email digest and push about a user's suggestion (EN-9874,
  # EN-9875). Nothing is sent, and the weekly planning does not change, until
  # NEXT_STEPS_NOTIFICATIONS_ENABLED is "true".
  module Notifications
    def self.enabled?
      ENV['NEXT_STEPS_NOTIFICATIONS_ENABLED'].to_s.downcase == 'true'
    end
  end
end
