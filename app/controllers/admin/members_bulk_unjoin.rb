module Admin
  # Cancels the join requests of several members at once, from the members
  # tables of the back-office (groups, events, actions).
  module MembersBulkUnjoin
    extend ActiveSupport::Concern

    private

    # The creator can never be unsubscribed this way, like the single "Désinscrire" button that is hidden for them.
    def unjoin_members(joinable, back_path)
      user_ids = Array(params[:user_ids]).map(&:to_i).uniq - [joinable.user_id]

      # `redirect_to ..., error:` would be ignored: only notice and alert are flash types of redirect_to
      if user_ids.empty?
        flash[:error] = "Aucun membre sélectionné"
        return redirect_to(back_path)
      end

      requests = joinable.join_requests.accepted.where(user_id: user_ids).to_a
      failed = requests.reject do |join_request|
        join_request.status = :cancelled
        join_request.save
      end

      if failed.any?
        flash[:error] = "#{failed.count} membre(s) n'ont pas pu être désinscrits"
        redirect_to back_path
      else
        redirect_to back_path, notice: "#{requests.count} membre(s) désinscrit(s)"
      end
    end
  end
end
