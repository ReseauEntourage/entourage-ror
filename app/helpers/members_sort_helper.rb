module MembersSortHelper
  # Header link that sorts a members table by +key+ (click again to reverse).
  def members_sort_link(label, key)
    active = params[:sort] == key.to_s
    descending = active && params[:dir] == 'desc'
    arrow = active ? (descending ? ' ▼' : ' ▲') : ''

    link_to "#{label}#{arrow}",
      url_for(request.query_parameters.merge(sort: key, dir: active && !descending ? 'desc' : 'asc', page: nil))
  end

  # "Genre" cell of a members table: the gender chosen in the profile, with the
  # profile photo as a thumbnail to check that both match. No query: the avatar
  # URL is built from the user's own columns, so it stays free of N+1 as long
  # as the members are preloaded.
  def member_gender_cell(member)
    gender = UserServices::Options::GENDERS[member.gender.to_s.to_sym] || UserServices::Options::GENDERS[:secret]
    avatar = user_avatar_image(member, alt: member.full_name, title: member.full_name, loading: 'lazy',
                                       style: 'width: 40px; height: 40px; border-radius: 50%; object-fit: cover; margin-right: 8px; vertical-align: middle')

    safe_join([avatar, gender].compact)
  end
end
