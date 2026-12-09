class OpenaiRequest < ApplicationRecord
  belongs_to :instance, polymorphic: true

  # when adding a new module_type, it would be required to:
  # 1. create a new openai_assistant instance
  # 2. create a class that inherits from BasicPerformer. Check OffensePerformer for example
  # 3. add this class to performer_instance method
  # 4. create a response class that inherits from BasicResponse. Check MatchingResponse for evample
  # 5. add this class to performer_response method
  enum module_type: {
    matching: 'matching',
    offense: 'offense'
  }

  after_commit :run, on: :create

  def fetch_instance
    instance_class.constantize.find(instance_id)
  end

  def instance_baseclass
    instance_class.constantize.base_class.find(instance_id)
  end

  def error?
    status.to_s == 'error'
  end

  def assistant_link
    "https://platform.openai.com/playground/assistants?assistant=#{openai_assistant_id}"
  end

  def thread_link
    "https://platform.openai.com/threads/#{openai_thread_id}"
  end

  def response_valid?
    response_instance.valid?
  end

  def formatted_response
    response_instance.parsed_response
  end

  # add module_type case if needed
  def response_instance
    @response_instance ||= begin
      if matching?
        OpenaiServices::MatchingResponse.new(response: safe_json_parse(response))
      elsif offense?
        OpenaiServices::OffenseResponse.new(response: safe_json_parse(response))
      end
    end
  end

  # add module_type case if needed
  def performer_instance
    if matching?
      MatchingServices::Performer.new(openai_request: self)
    elsif offense?
      OpenaiServices::OffensePerformer.new(openai_request: self)
    end
  end

  attr_accessor :forced_matching

  PENDING = 'pending'.freeze

  scope :pending_matching, -> { where(module_type: 'matching', status: PENDING) }

  # The matching runs on our servers but not at once: loading the model costs a dyno of 1 GB or more, so the
  # request waits (status pending) for the next run of semantic_matching:process_pending, scheduled every
  # hour (MatchingServices::PendingProcessor). Offense still calls OpenAI.
  def run
    return mark_pending if matching?

    OpenaiRequestJob.perform_later(id)
  end

  def pending?
    status.to_s == PENDING
  end

  # a new run is due: the previous result is outdated, the matchings of the entraide are kept until the new run replaces them
  def mark_pending
    update_columns(status: PENDING, error: nil, run_ends_at: nil, updated_at: Time.current)
  end

  def safe_json_parse json_string
    return Hash.new unless json_string.present?

    JSON.parse(json_string)
  rescue JSON::ParserError
    {}
  end
end
