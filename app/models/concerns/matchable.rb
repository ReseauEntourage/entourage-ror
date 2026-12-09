module Matchable
  extend ActiveSupport::Concern

  included do
    # after commit: a job enqueued earlier could run before the new title or description is committed
    after_commit :match_on_save, on: [:create, :update], if: :matchable_field_changed?
    # the meaning of a closed entraide is no longer needed: it goes with it (closing an account closes its entraides)
    after_commit :forget_meaning, on: :update, if: -> { saved_change_to_status? && !status.to_s.in?(%w[open full]) }

    has_one :openai_request, as: :instance
    has_many :matchings, as: :instance
    has_many :matches, through: :matchings, source: :match
  end

  def matchings_with_notifications
    matchings.with_notifications_for_user(user)
  end

  def build_openai_request(attributes = {})
    super(attributes.merge(instance_class: self.class.name))
  end

  def matchable_field_changed?
    previous_changes.slice(:title, :name, :description).present?
  end

  def match
    @match ||= MatchStruct.new(instance: self)
  end

  # off until the matching is scheduled (MatchingServices::Policy.enabled?): the former matching called an
  # OpenAI API that no longer exists, and failed on every save
  def match_on_save
    return unless MatchingServices::Policy.enabled?

    match.on_save
  end

  def forget_meaning
    Embedding.where(embeddable_type: self.class.polymorphic_name, embeddable_id: id).delete_all
  end

  MatchStruct = Struct.new(:instance) do
    def initialize instance: nil
      @instance = instance
    end

    def on_save
      return @instance.openai_request.run if @instance.openai_request.present?

      ensure_openai_request_exists!
    end

    def ensure_openai_request_exists!
      return if @instance.openai_request

      @instance.build_openai_request(module_type: :matching).save!
    end
  end
end
