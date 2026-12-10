module ContentAlerts
  # The push and the in-app notification of an alert. The title is the title of the content, as its author wrote
  # it, so that it reads at once on the screen; the body is a short sentence. Never the text of the request (it
  # would show on a locked screen), never the name of the author of the content, no sender.
  # Through the existing pipeline: blocked users, tokens, the notification setting of the type.
  class Notification
    def initialize user, target
      @user = user
      @target = target
    end

    # @return [Boolean] false when neither the push nor the in-app notification may be sent
    def deliver
      instance = linked[:instance]
      instance_id = linked[:instance_id]

      push = push_allowed?(instance, instance_id)
      inapp = NotificationPermission.notify_inapp?(user, instance, instance_id)
      return false unless push || inapp

      send_push(instance, instance_id) if push
      send_inapp(instance, instance_id) if inapp

      true
    end

    def title
      target.title.to_s
    end

    def body
      reasons.with_locale { I18n.t('content_alerts.push.body') }
    end

    private

    attr_reader :user, :target

    def reasons
      @reasons ||= NextSteps::Reasons.new(user)
    end

    def linked
      @linked ||= PushNotificationLinker.get(Entourage.unscoped.find(target.id).then { |record| typed(record) })
    end

    # the linker tells an outing from an offer from a request by the class
    def typed record
      return Outing.unscoped.find(record.id) if record.group_type == 'outing'

      (record.entourage_type == 'contribution' ? Contribution : Solicitation).unscoped.find(record.id)
    end

    def push_allowed? instance, instance_id
      return false if user.blocked?
      return false if UserServices::UserApplications.new(user: user).app_tokens.empty?

      NotificationPermission.notify_push?(user, instance, instance_id)
    end

    def send_push instance, instance_id
      PushNotificationService.new.send_notification(
        nil, text(title), text(body), [user], instance, instance_id, linked.slice(:instance, :instance_id).merge(tracking: :content_alert)
      )
    end

    def send_inapp instance, instance_id
      InappNotificationServices::Builder.new(user).instanciate(
        context: 'content_alert', sender_id: nil,
        instance: instance, instance_id: instance_id, post_id: nil,
        referent: instance, referent_id: instance_id,
        title: title, content: body
      )
    end

    # already in the user's locale; "%" escaped for I18nStruct#to
    def text value
      PushNotificationTrigger::I18nStruct.new(text: value.to_s.gsub('%', '%%'))
    end
  end
end
