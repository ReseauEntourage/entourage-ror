module MembersSortHelper
  # Header link that sorts a members table by +key+ (click again to reverse).
  def members_sort_link(label, key)
    active = params[:sort] == key.to_s
    descending = active && params[:dir] == 'desc'
    arrow = active ? (descending ? ' ▼' : ' ▲') : ''

    link_to "#{label}#{arrow}",
      url_for(request.query_parameters.merge(sort: key, dir: active && !descending ? 'desc' : 'asc', page: nil))
  end
end
