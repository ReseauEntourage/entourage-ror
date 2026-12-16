module UserServices
  # Builds the "circle" of a user: the people within reach, in three clouds.
  #
  # - close:  everyone the user has a private conversation with
  # - events: everyone who attended an outing the user attended (n+1)
  # - groups: members of the user's default neighborhood (n+2)
  #
  # A person appears in the closest cloud only, and the user never appears.
  class CircleFinder
    DEFAULT_LIMIT = 60
    MAX_LIMIT = 200

    Result = Struct.new(:close, :events, :groups, :counts, keyword_init: true)

    def initialize(user, limit: DEFAULT_LIMIT)
      @user = user
      @limit = [[limit.to_i, 1].max, MAX_LIMIT].min
    end

    def call
      close_ids = visible(conversation_member_ids)
      events_ids = visible(outing_member_ids) - close_ids
      groups_ids = visible(neighborhood_member_ids) - close_ids - events_ids

      Result.new(
        close: users(close_ids),
        events: users(events_ids),
        groups: users(groups_ids),
        counts: { close: close_ids.count, events: events_ids.count, groups: groups_ids.count }
      )
    end

    private

    attr_reader :user, :limit

    def accepted_join_requests
      JoinRequest.accepted
    end

    def joined_ids(group_type)
      accepted_join_requests
        .where(user_id: user.id, joinable_type: 'Entourage', joinable_id: Entourage.where(group_type: group_type).select(:id))
        .select(:joinable_id)
    end

    def members_of_entourages(group_type)
      accepted_join_requests
        .where(joinable_type: 'Entourage', joinable_id: joined_ids(group_type))
        .where.not(user_id: user.id)
        .distinct
        .pluck(:user_id)
    end

    def conversation_member_ids
      members_of_entourages(:conversation)
    end

    def outing_member_ids
      members_of_entourages(:outing)
    end

    def neighborhood_member_ids
      neighborhood = user.default_neighborhood
      return [] unless neighborhood

      accepted_join_requests
        .where(joinable_type: 'Neighborhood', joinable_id: neighborhood.id)
        .where.not(user_id: user.id)
        .distinct
        .pluck(:user_id)
    end

    # keeps only validated, non deleted users the current user did not block
    def visible(ids)
      return [] if ids.empty?

      User.where(id: ids - user.blocked_user_ids).validated.where(deleted: false).pluck(:id)
    end

    def users(ids)
      User.where(id: ids).order(:id).limit(limit)
    end
  end
end
