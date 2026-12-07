class MemberMailer < MailjetMailer
  default from: 'contact@entourage.social'

  def welcome(user)
    mailjet_email to: user,
                  template_id: 8166466,
                  campaign_name: 'welcome',
                  from: email_with_name('contact@entourage.social', 'Le Réseau Entourage'),
                  variables: {
                    outings_url: Entourage.share_url(:outings),
                    outings: Outing.future_or_ongoing.welcome_category.limit(3).map { |outing|
                      {
                        name: outing.title,
                        address: outing.event_url,
                        date: I18n.l(outing.metadata[:starts_at].to_date, format: :short, locale: user.lang),
                        hour: outing.metadata[:starts_at].strftime('%Hh%M'),
                        image_url: outing.image_url_with_size(:landscape_url, :medium),
                        url: outing.share_url
                      }
                    }
                  }
  end

  def congratulations_new_badge(user, badge_tag, awarded_at)
    data = UserBadge.display_data_for(badge_tag, locale: user.lang)

    return unless data

    mailjet_email to: user,
                  template_id: 8099538,
                  campaign_name: 'badge_congratulations',
                  variables: {
                    badge_image_url: UserBadge.image_url_for(badge_tag),
                    badge_nom: data[:nom],
                    badge_description: data[:description],
                    badge_date: I18n.l(awarded_at.to_date, format: :long, locale: user.lang),
                    badges: UserBadge.share_url,
                    deeplink_badges: UserBadge.share_url,
                  }
  end

  def first_steps_invitation(user)
    outings = Outing.first_steps_category.future_or_ongoing.default_order.limit(3)

    return unless outings.any?

    mailjet_email to: user,
                  template_id: 7996265,
                  campaign_name: 'first_steps_invitation',
                  deliver_only_once: true,
                  variables: {
                    outings: outings.map { |outing|
                      {
                        name: outing.title,
                        # the template tests outing.address and outing.image_url:
                        # Mailjet blocks the message when a key is missing, so always send them
                        address: outing.event_url.to_s, # first steps are online: the address is the video link
                        date: I18n.l(outing.metadata[:starts_at].to_date, format: :short, locale: user.lang),
                        hour: outing.metadata[:starts_at].strftime('%Hh%M'),
                        image_url: outing.image_url_with_size(:landscape_url, :medium).to_s,
                        url: outing.share_url,
                        women_only: outing.reserved_female == true
                      }
                    }
                  }
  end

  def papotages_invitation_j7(user)
    outings = Outing.papotages.future_or_ongoing.default_order.limit(3)

    return unless outings.any?

    mailjet_email to: user,
                  template_id: 8016225,
                  campaign_name: 'papotages_invitation_j7',
                  deliver_only_once: true,
                  variables: {
                    outings: outings.map { |outing|
                      {
                        name: outing.title,
                        # the template tests outing.address and outing.image_url:
                        # Mailjet blocks the message when a key is missing, so always send them
                        address: outing.event_url.to_s, # papotages are online: the address is the video link
                        date: I18n.l(outing.metadata[:starts_at].to_date, format: :short, locale: user.lang),
                        hour: outing.metadata[:starts_at].strftime('%Hh%M'),
                        image_url: outing.image_url_with_size(:landscape_url, :medium).to_s,
                        url: outing.share_url,
                        women_only: outing.reserved_female == true
                      }
                    }
                  }
  end

  def incomplete_profile(user)
    mailjet_email to: user,
                  template_id: 6174246,
                  campaign_name: 'onboarding_incomplete_profile'
  end

  def first_steps_papotages_invitation(user, papotages)
    return unless papotages.any?

    mailjet_email to: user,
                  template_id: 8019081,
                  campaign_name: 'first_steps_papotages_invitation',
                  deliver_only_once: true,
                  variables: {
                    outings_url: Entourage.share_url(:outings),
                    outings: papotages.map { |papotage|
                      {
                        name: papotage.title,
                        # the template tests outing.address, outing.image_url and outing.women_only:
                        # Mailjet blocks the message when a key is missing, so always send them
                        address: papotage.event_url.to_s, # papotages are online: the address is the video link
                        date: I18n.l(papotage.metadata[:starts_at].to_date, format: :short, locale: user.lang),
                        hour: papotage.metadata[:starts_at].strftime('%Hh%M'),
                        image_url: papotage.image_url_with_size(:landscape_url, :medium).to_s,
                        url: papotage.share_url,
                        women_only: papotage.reserved_female == true
                      }
                    }
                  }
  end

  def onboarding_day_8(user)
    mailjet_email to: user,
                  template_id: 452755,
                  campaign_name: 'onboarding_j_8'
  end

  def unseen_video_day_5(user)
    welcome_video = Resource.find_by(tag: :welcome)
    return unless welcome_video

    mailjet_email to: user,
                  template_id: 7995949,
                  campaign_name: 'relance_video_j_5',
                  deliver_only_once: true,
                  variables: {
                    video_url: welcome_video.share_url
                  }
  end

  def action_follow_up_day_15(action)
    mailjet_email to: action.user,
                  template_id: 452754,
                  campaign_name: 'action_suivi_j_10',
                  variables: {
                    entourage_title: action.title,
                    entourage_share_url: action.share_url,
                    action: {
                      title: action.title,
                      url: action.share_url
                    }
                  }
  end

  def weekly_planning user, action_ids, outing_ids
    return unless outing_ids.any? || action_ids.any?

    template_id = user.ask_for_help? ? 5995407 : 5935421
    user_profile = user.is_ask_for_help? ? :ask_for_help : :offer_help

    actions = Action.where(id: action_ids).limit(3)
    outings = Outing.where(id: outing_ids).limit(3)

    action_url = Entourage.share_url(user.is_ask_for_help? ? :contributions : :solicitations)
    outing_url = Entourage.share_url(:outings)

    moderator = ModerationServices.moderator_for_user(user)

    mailjet_email to: user,
                  template_id: template_id,
                  campaign_name: 'planning_hebdo',
                  variables: {
                    user_profile: user_profile,
                    action_count: actions.count,
                    actions_url: action_url,
                    actions: actions.map { |action|
                      {
                        name: action.title,
                        address: action.metadata[:city],
                        description: action.description,
                        image_url: action.image_url_with_size(:image_url, :medium),
                        url: action.share_url
                      }
                    },
                    outing_count: outings.count,
                    outings_url: outing_url,
                    outings: outings.map { |outing|
                      {
                        name: outing.title,
                        address: outing.online? ? outing.event_url : outing.metadata[:display_address],
                        date: I18n.l(outing.metadata[:starts_at].to_date, format: :short, locale: user.lang),
                        hour: outing.metadata[:starts_at].strftime('%Hh%M'),
                        image_url: outing.image_url_with_size(:landscape_url, :medium),
                        url: outing.share_url,
                        reserved_female: outing.reserved_female
                      }
                    },
                    moderator: {
                      name: moderator.first_name,
                      email: moderator.email,
                      phone: moderator.phone,
                      image_url: UserServices::Avatar.new(user: moderator).thumbnail_url,
                    }
                  }
  end

  # The weekly suggestion digest (EN-9874, design.md decision 5). The
  # variables come from NextSteps::Notifications::Content, computed once by
  # NextStepNotificationJob. Passed as a list, so that mailjet_email adds no
  # login link and no user id; the hero link is marked auth=false, so that
  # mailjet_email adds no login token to it: no link of the digest signs in.
  # @param notification [NextStepNotification] the reserved email row
  # @param variables [Hash] NextSteps::Notifications::Content#variables
  def next_step_digest notification, variables
    variables = variables.merge(hero_url: without_login_token(variables[:hero_url]))

    mailjet_email to: notification.user,
                  template_id: 8544019, # API id of the template, not the 14519704 of the Mailjet editor URL
                  campaign_name: 'next_step_digest',
                  unsubscribe_category: :next_step_digest,
                  payload: { next_step_notification_id: notification.id },
                  variables: [:first_name, variables]
  end

  def poi_report(poi, user, message)
    if ENV.key? 'POI_REPORT_EMAIL'
      @poi = poi
      @user = user
      @message = message

      mail(to: ENV['POI_REPORT_EMAIL'], subject: 'Correction de POI')
    else
      logger.warn 'Could not deliver POI report. Please provide POI_REPORT_EMAIL as an environment variable'
    end
  end

  def user_export user_id:, recipient:, cci:
    attachments['user-export.csv'] = File.read(
      UserServices::Exporter.new(user: User.find(user_id)).csv
    )

    mail(
      to: recipient,
      bcc: cci,
      subject: "Export des données personnelles d'Entourage"
    )
  end

  def users_csv_export user_ids, recipient
    attachments['users-csv-export.csv'] = File.read(
      UserServices::ListExporter.export(user_ids)
    )

    mail(
      to: recipient,
      subject: 'Export des utilisateurs'
    )
  end

  def entourages_csv_export entourage_ids, recipient
    attachments['entourages-csv-export.csv'] = File.read(
      EntourageServices::ListExporter.export(entourage_ids)
    )

    mail(
      to: recipient,
      subject: 'Export des actions et événements'
    )
  end

  def pois_csv_export poi_ids, recipient
    attachments['pois-csv-export.csv'] = File.read(
      PoiServices::ListExporter.export(poi_ids)
    )

    mail(
      to: recipient,
      subject: 'Export des pois'
    )
  end

  def poi_import csv:, recipient:
    PoiServices::Importer.read(csv: CSV.parse(csv, headers: true)) do |successes, errors|
      @successes = successes
      @errors = errors

      mail to: recipient, subject: 'Import de POI'
    end
  end

  private

  # mailjet_email adds a login token to the webapp URLs of the top-level
  # variables (WEBSITE_URL/app…), unless they carry auth=false, which it then
  # removes: the URL is sent bare.
  def without_login_token url
    return url unless url.is_a?(String)
    return url unless url.match?(%r{^#{Regexp.escape(ENV['WEBSITE_URL'].to_s)}/(app|deeplink|entourages)([/?]|$)}) ||
                      url.match?(%r{^#{Regexp.escape(ENV['WEBSITE_APP_URL'].to_s)}/actions([/?]|$)})

    uri = URI(url)
    params = CGI.parse(uri.query || '')
    params['auth'] = ['false']
    uri.query = URI.encode_www_form(params)
    uri.to_s
  end
end
