module ContentAlerts
  # Can a person see a content in the app, and would telling them about it make sense (design.md of
  # add-new-content-alerts, decision 3). The rules of the home card (NextSteps::Providers, NextSteps::Exclusions),
  # applied to one pair: own content, blocked members, women-only events, events and requests already joined or
  # answered, closed or past contents, contents beyond the travel distance of the person.
  class Visibility
    # events further away than this are not suggested (NextSteps::Providers::HORIZON)
    HORIZON = NextSteps::Providers::HORIZON

    attr_reader :user, :now

    def initialize user, now: Time.current
      @user = user
      @now = now
      @exclusions = NextSteps::Exclusions.new(user, placement: :hero, now: now)
    end

    # @param subject [Entourage] the request or the offer of the person
    # @param target [Entourage] the content
    # @return [Symbol, nil] why the person must not be told, nil when they can be
    def reason subject, target
      return :not_visible if target.user_id == user.id
      return :not_visible if exclusions.blocked_user_ids.include?(target.user_id)

      reason = target.group_type == 'outing' ? outing_reason(target) : action_reason(target)
      return reason if reason

      :not_visible unless within_reach?(subject, target)
    end

    private

    attr_reader :exclusions

    def outing_reason target
      outings = Outing
        .active
        .for_user(user)
        .future
        .where("entourages.metadata->>'starts_at' <= ?", now + HORIZON)
        .where(exclusions.not_joined_entourage_sql)
        .where(id: target.id)
      outings = outings.where("COALESCE(entourages.metadata->>'reserved_female', 'false') <> 'true'") if user.male?

      :gone unless outings.exists?
    end

    def action_reason target
      klass = target.entourage_type.to_s == 'contribution' ? Contribution : Solicitation
      return :gone unless klass.active.where(id: target.id).exists?

      :not_visible if exclusions.answered_action?(target)
    end

    # An online event has no place; the others must be within the travel distance of the person, measured from
    # their request or offer.
    def within_reach? subject, target
      return true if target.group_type == 'outing' && target.online?
      return false unless subject.latitude.present? && subject.longitude.present? && target.latitude.present? && target.longitude.present?

      distance = Geocoder::Calculations.distance_between([subject.latitude, subject.longitude], [target.latitude, target.longitude], units: :km)

      distance <= UserService.travel_distance(user: user).to_f
    end
  end
end
