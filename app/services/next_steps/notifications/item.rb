module NextSteps
  module Notifications
    # A suggestion as the weekly sends see it, whether the hero (NextStep) or
    # one of the "others" (Selector::Choice).
    Item = Struct.new(:kind, :target, :target_type, :target_id, :target_ids, :reason_codes, :mode, :need_title, keyword_init: true)

    class Item
      # @param need_title [String, nil] title of the need, for the "others" chosen in need mode
      def self.from suggestion, need_title: nil
        if suggestion.is_a?(NextStep)
          new(
            kind: suggestion.kind,
            target: suggestion.target,
            target_type: suggestion.target_type,
            target_id: suggestion.target_id,
            target_ids: suggestion.target_ids || [],
            reason_codes: suggestion.reason_codes || [],
            mode: suggestion.mode,
            need_title: suggestion.mode == 'need' ? Solicitation.unscoped.find_by(id: suggestion.need_id)&.title : nil
          )
        else
          candidate = suggestion.candidate

          new(
            kind: candidate.kind,
            target: candidate.target,
            target_type: candidate.target_type,
            target_id: candidate.target_id,
            target_ids: candidate.target_ids || [],
            reason_codes: candidate.reason_codes || [],
            mode: suggestion.mode,
            need_title: suggestion.mode == 'need' ? need_title : nil
          )
        end
      end

      def national_group?
        %w[neighborhood post_message].include?(kind) && target.respond_to?(:national?) && target.national?
      end

      def online?
        kind == 'outing' && target.respond_to?(:online?) && target.online?
      end

      # The first reading of a content path
      def first_resource
        return unless kind == 'content_path'

        @first_resource = Resource.find_by(id: target_ids.first) unless defined?(@first_resource)
        @first_resource
      end
    end
  end
end
