# The emails the platform sends, one entry per Mailjet campaign (the `campaign_name` given to
# MailjetMailer#mailjet_email, or the X-Mailjet-Campaign header of the mailers that do not use
# it). It is what the back-office emails page tracks (MailjetDashboardService): the useful
# campaigns, and only them.
#
# - ACTIVE: the campaigns that are tracked. `silence_after` is how long the campaign may go
#   without sending anything before the page flags it "silencieux": it must be longer than the
#   longest quiet period seen in normal operation, and nil for the campaigns that are too
#   occasional to tell a silence from a quiet period. It is a guess to adjust, not a measure.
# - RETIRED: the campaigns that are not tracked any more (their code was removed or is not
#   scheduled). They are ignored even when Mailjet still lists them.
#
# A campaign that Mailjet receives but that is in neither list is shown apart on the page when it
# sent something recently, and spec/services/mail_campaigns_spec.rb fails when a campaign name of
# the code is in neither list: adding an email means adding its entry here.
module MailCampaigns
  Campaign = Struct.new(:name, :trigger, :silence_after, :templates, keyword_init: true)

  ACTIVE = [
    Campaign.new(
      name: 'welcome', templates: [8166466], silence_after: 3.days,
      trigger: "Inscription d'un membre avec une adresse email (UserServices::UserBuilder)"
    ),
    Campaign.new(
      name: 'first_steps_invitation', templates: [7996265], silence_after: 14.days,
      trigger: "15 min après la vidéo d'accueil vue (SendFirstStepsInvitationJob), si un webinaire d'accueil est à venir"
    ),
    Campaign.new(
      name: 'relance_video_j_5', templates: [7995949], silence_after: 3.days,
      trigger: "onboarding_sequence:send_emails (toutes les 10 min) : 5 jours après l'inscription, vidéo d'accueil non vue"
    ),
    Campaign.new(
      name: 'action_suivi_j_10', templates: [452754], silence_after: 7.days,
      trigger: "onboarding_sequence:send_emails : 15 jours après la création d'une action (le nom de la campagne dit J+10)"
    ),
    Campaign.new(
      name: 'onboarding_incomplete_profile', templates: [6174246], silence_after: 3.days,
      trigger: 'onboarding_sequence:send_incomplete_profile_email (toutes les heures) : profil incomplet'
    ),
    Campaign.new(
      name: 'papotages_invitation_j7', templates: [8016225], silence_after: 7.days,
      trigger: 'onboarding_sequence:papotages_invitation (12:00 UTC) : J+7 après la première connexion, si un papotage est à venir'
    ),
    Campaign.new(
      name: 'first_steps_papotages_invitation', templates: [8019081], silence_after: 14.days,
      trigger: "onboarding_sequence:send_papotages_invitation_email (12:00 UTC) : lendemain d'une inscription à un webinaire d'accueil, si un papotage est à venir"
    ),
    Campaign.new(
      name: 'planning_hebdo', templates: [5935421, 5995407], silence_after: 8.days,
      trigger: 'Lundi : outings:send_email_with_upcoming (8:00 UTC) et repli de next_steps:notify'
    ),
    Campaign.new(
      name: 'next_step_digest', templates: [8544019], silence_after: 8.days,
      trigger: 'Lundi : next_steps:notify (8:00 UTC)'
    ),
    Campaign.new(
      name: 'event_created_confirmation', templates: [7727918], silence_after: 7.days,
      trigger: "Création d'un événement (Outing#send_creation_confirmation)"
    ),
    Campaign.new(
      name: 'event_joined_confirmation', templates: [6174412], silence_after: 7.days,
      trigger: "Inscription à un événement sans limite de places (JoinRequestObserver)"
    ),
    Campaign.new(
      name: 'event_participation_reminder', templates: [6174429], silence_after: nil,
      trigger: "outings:send_email_as_reminder (8:00 UTC) : veille d'un événement physique sans limite de places organisé par l'équipe"
    ),
    Campaign.new(
      name: 'badge_congratulations', templates: [8099538], silence_after: 3.days,
      trigger: "Attribution d'un badge (BadgeService)"
    ),
    *BadgeMailer::REVERSIBLE_BADGE_TAGS.map { |tag|
      Campaign.new(
        name: "badge_warning_#{tag}", templates: [8099655], silence_after: nil,
        trigger: "badges:deactivation_warning (10:00 UTC) : badge qui risque d'expirer dans 7 jours"
      )
    },
    *BadgeMailer::REVERSIBLE_BADGE_TAGS.map { |tag|
      Campaign.new(
        name: "badge_deactivated_#{tag}", templates: [8103988], silence_after: nil,
        trigger: 'Désactivation du badge (BadgeSubscriber)'
      )
    },
    Campaign.new(
      name: 'org_admin_invitation', templates: [], silence_after: nil,
      trigger: "Invitation d'un membre d'une organisation (OrganizationAdminMailer, vue Rails sans template Mailjet)"
    )
  ].freeze

  # name => why it is not tracked
  RETIRED = {
    'onboarding_j_8' => 'méthode et template 452755 supprimés : son appel était déjà commenté',
    'onboarding_j_14' => 'template supprimé, mailer retiré du code le 21/07/2026',
    'relance_j_20' => 'template supprimé, mailer retiré du code le 21/07/2026',
    'unread_reminder' => "code conservé, mais la tâche unread_reminder_email n'est pas dans Heroku Scheduler (vérifié le 09/12/2026)"
  }.freeze

  def self.active
    ACTIVE
  end

  # @return [Campaign, nil] the tracked campaign of this name
  def self.find(name)
    active.find { |campaign| campaign.name == name.to_s }
  end

  def self.retired?(name)
    RETIRED.key?(name.to_s)
  end
end
