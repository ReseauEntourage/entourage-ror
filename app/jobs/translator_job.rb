class TranslatorJob
  include Sidekiq::Worker

  # a few attempts over about an hour: the failures of the service (down, quota) pass; the notification of the
  # message does not wait for them (see Translatable#translate!)
  sidekiq_options retry: 8, queue: :translation

  def perform class_name, id
    return unless record = class_name.constantize.unscoped.find_by(id: id)

    record.translate!
  rescue TranslationServices::GoogleClient::RequestFailed => e
    raise if e.retryable?

    # the key is refused or the request invalid: trying again would not change it, and would hide it
    Sentry.capture_exception(e)
  end

  def self.perform_later class_name, id
    TranslatorJob.perform_async(class_name, id)
  end
end
