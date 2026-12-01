module NextSteps
  module Notifications
    # The weekly push of a suggestion (design.md, decision 6), through the
    # existing pipeline (PushNotificationService: blocked users, tokens, Rpush).
    #
    # extra is the one of the current pushes for the same target, with two
    # exceptions: a reading path sends "resources" and a lieu solidaire "pois",
    # the plural values both apps understand (iOS ignores "resource" and "poi").
    # The push setting of the type applies through the referent: events,
    # groups and requests for help; the other types have no setting.
    module Push
      LINKED_KINDS = %w[outing neighborhood post_message action].freeze

      class << self
        # Can a push be sent now: a device, not blocked, the type not turned off
        def allowed? user, item
          return false if user.blocked?
          return false if UserServices::UserApplications.new(user: user).app_tokens.empty?

          instance, instance_id = referent(item)
          NotificationPermission.notify_push?(user, instance, instance_id)
        end

        # @return [Boolean] false when there is nothing to say (target gone)
        def deliver user, item
          content = PushContent.new(user, item)
          return false unless content.available?

          instance, instance_id = referent(item)

          PushNotificationService.new.send_notification(
            nil,
            text(content.title),
            text(content.body),
            [user],
            instance,
            instance_id,
            extra(item)
          )

          true
        end

        # @return [Hash] { instance:, instance_id: } or {}
        def extra item
          case item.kind
          when *LINKED_KINDS
            item.target ? PushNotificationLinker.get(item.target).slice(:instance, :instance_id) : {}
          when 'content_path'
            item.first_resource ? { instance: 'resources', instance_id: item.first_resource.id } : {}
          when 'poi'
            item.target ? { instance: 'pois', instance_id: item.target.id } : {}
          else
            {}
          end
        end

        # the instance whose push setting applies; [nil, nil] for the types without a setting
        def referent item
          return [nil, nil] unless LINKED_KINDS.include?(item.kind) && item.target

          PushNotificationLinker.get(item.target).values_at(:instance, :instance_id)
        end

        private

        # already in the user's locale; "%" escaped for I18nStruct#to
        def text value
          PushNotificationTrigger::I18nStruct.new(text: value.to_s.gsub('%', '%%'))
        end
      end
    end
  end
end
