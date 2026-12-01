module NextSteps
  module Notifications
    # The variables of the weekly digest (design.md, decision 9; contract of
    # EN-9874): the hero with its reason, then up to 3 others. The reasons come
    # from NextSteps::Reasons, like in the app, in the gentle variant for a
    # person in precarity, without the "popular" code for a group (no number of
    # members). Never a mention of the profile, the segment or an absence.
    class Content
      OTHERS_ICONS = {
        'outing' => "\u{1F4C5}",
        'action' => "\u{1F91D}",
        'neighborhood' => "\u{1F465}",
        'post_message' => "\u{1F465}",
        'content_path' => "\u{1F4D6}",
        'smalltalk' => "\u{1F4AC}",
        'poi' => "\u{1F4CD}",
        'become_ambassador' => "\u{1F64B}"
      }.freeze

      GROUP_KINDS = %w[neighborhood post_message].freeze

      # @param hero [NextStep]
      # @param others [Array<Selector::Choice>]
      # @param need_title [String, nil] title of the need, for the others chosen in need mode
      def initialize user, hero:, others: [], need_title: nil
        @user = user
        @reasons = Reasons.new(user)
        @hero = Item.from(hero)
        @others = others.first(Selector::OTHERS_COUNT).map { |other| Item.from(other, need_title: need_title) }
      end

      # @return [Hash] the template variables, without the links' tokens
      def variables
        reasons.with_locale do
          {
            subject: push_content(hero).title,
            section_title: I18n.t("next_steps.notifications.email.section_title.#{reasons.variant}"),
            hero_type_label: type_label(hero),
            hero_title: title(hero),
            hero_meta: meta(hero).to_s,
            hero_image_url: image_url(hero).to_s,
            hero_reason: reason(hero),
            hero_cta_label: I18n.t("next_steps.notifications.email.cta.#{hero.kind}"),
            hero_url: Links.for(hero),
            others_title: others.any? ? I18n.t("next_steps.notifications.email.others_title.#{reasons.variant}") : '',
            others: others.map do |item|
              { title: title(item), subtitle: subtitle(item), url: Links.for(item), icon: OTHERS_ICONS.fetch(item.kind, '') }
            end
          }
        end
      end

      # The others as they were sent, to keep with the send
      # @return [Array<Hash>]
      def frozen_others
        reasons.with_locale do
          others.map do |item|
            {
              kind: item.kind,
              target_type: item.target_type,
              target_id: item.target_id,
              target_ids: item.target_ids,
              title: title(item),
              subtitle: subtitle(item)
            }
          end
        end
      end

      private

      attr_reader :user, :reasons, :hero, :others

      def push_content item
        PushContent.new(user, item)
      end

      def type_label item
        I18n.t("next_steps.notifications.email.type_labels.#{item.kind}")
      end

      def title item
        target = item.target

        case item.kind
        when 'outing', 'action' then target&.title.to_s
        when 'neighborhood', 'post_message', 'poi' then target&.name.to_s
        else I18n.t("next_steps.notifications.email.titles.#{item.kind}")
        end
      end

      # date, place or kind of group: never a distance for an online event or a group
      def meta item
        target = item.target
        separator = I18n.t('next_steps.notifications.email.meta_separator')

        case item.kind
        when 'outing'
          return unless target&.starts_at

          place = item.online? ? I18n.t('next_steps.notifications.email.online') : distance(item)
          [push_content(item).date_time(target.starts_at), place].compact.join(separator)
        when 'action', 'poi'
          distance(item)
        when 'neighborhood', 'post_message'
          I18n.t('next_steps.notifications.email.national_group') if item.national_group?
        end
      end

      def subtitle item
        meta(item).presence || type_label(item)
      end

      def distance item
        label = reasons.distance_label(item.target)

        I18n.t('next_steps.notifications.email.distance', distance: label) if label
      end

      def image_url item
        target = item.target

        case item.kind
        when 'outing' then target&.image_url_with_size(:landscape_url, :medium)
        when 'action' then target&.image_url_with_size(:image_url, :medium)
        when 'neighborhood', 'post_message' then target&.image_url
        when 'content_path' then item.first_resource&.image_url_with_size(:medium)
        end
      end

      # Never a number of members for a group, never a distance for an online
      # event or a group (spec « Contenu des envois »).
      def reason item
        codes = item.reason_codes
        codes -= ['popular'] if GROUP_KINDS.include?(item.kind)
        codes -= ['near_you'] if item.online? || GROUP_KINDS.include?(item.kind)

        reasons.phrases(codes: codes, target: item.target, need_title: item.need_title).map { |phrase| phrase[:text] }.join(' ')
      end
    end
  end
end
