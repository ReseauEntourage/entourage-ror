Rails.application.config.to_prepare do
  BadgeSubscriber.register!
  NextStepRealisationSubscriber.register!
  Supervision::RequestTimings.register! # duration of every request, for the supervision pages
end
