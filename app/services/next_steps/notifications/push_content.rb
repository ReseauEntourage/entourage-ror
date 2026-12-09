module NextSteps
  module Notifications
    # Title and body of the push of a suggestion (design.md, decision 6; spec
    # « Contenu des envois »): the title says the type, the body the precise
    # thing. The title is also the subject of the digest. No gentle variant:
    # neither carries a reason, a profile or a segment. Never a number of
    # members, never a distance for an online event or a national group.
    class PushContent
      attr_reader :item

      def initialize user, item
        @reasons = Reasons.new(user)
        @item = item
      end

      # nil when the target the body needs is gone
      def available?
        !body_values.nil?
      end

      def title
        reasons.with_locale { I18n.t("next_steps.notifications.push.#{variant}.title") }
      end

      def body
        values = body_values
        return unless values

        reasons.with_locale do
          key = values.key?(:distance) || !distance_variant? ? 'body' : 'body_without_distance'
          I18n.t("next_steps.notifications.push.#{variant}.#{key}", **values)
        end
      end

      # "event", "online_event", "local_group"…: the line of the table
      def variant
        case item.kind
        when 'outing' then item.online? ? 'online_event' : 'event'
        when 'neighborhood' then item.national_group? ? 'national_group' : 'local_group'
        when 'post_message' then item.national_group? ? 'joined_national_group' : 'post_message'
        else item.kind
        end
      end

      # "samedi 6 décembre à 15h"
      def date_time starts_at
        local = starts_at.in_time_zone(Reasons::TIME_ZONE)
        time = if local.min.zero?
          I18n.t('next_steps.notifications.time', hour: local.hour)
        else
          I18n.t('next_steps.notifications.time_with_minutes', hour: local.hour, minutes: format('%02d', local.min))
        end

        I18n.t('next_steps.notifications.date_time', date: reasons.date_label(starts_at), time: time)
      end

      private

      attr_reader :reasons

      def distance_variant?
        %w[action poi].include?(item.kind)
      end

      # nil when the target is gone
      def body_values
        target = item.target

        case item.kind
        when 'outing'
          return unless target&.starts_at

          reasons.with_locale { { title: target.title, date: date_time(target.starts_at) } }
        when 'action'
          return unless target

          with_distance(title: target.title)
        when 'neighborhood', 'post_message'
          target ? { name: target.name } : nil
        when 'poi'
          return unless target

          with_distance(name: target.name)
        when 'content_path'
          item.first_resource ? {} : nil
        else
          {}
        end
      end

      def with_distance values
        distance = reasons.with_locale { reasons.distance_label(item.target) }

        distance ? values.merge(distance: distance) : values
      end
    end
  end
end
