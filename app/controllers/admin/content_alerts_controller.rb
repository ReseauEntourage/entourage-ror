module Admin
  # The alerts about a new content that a moderator validates before they are sent (change add-new-content-alerts).
  # The counters are what decides, later, whether the sending can become automatic.
  class ContentAlertsController < Admin::BaseController
    layout 'admin_large'

    before_action :set_alert, only: [:approve, :reject]

    def index
      @status = ContentAlert::STATUSES.include?(params[:status]) ? params[:status] : 'proposed'
      @counts = ContentAlert.where('created_at >= ?', 30.days.ago).group(:status).count

      @content_alerts = ContentAlert.where(status: @status).order(created_at: :desc).page(page).per(per)
      @entraides = Entourage.unscoped.where(id: @content_alerts.flat_map { |alert| [alert.action_id, alert.target_id] }).index_by(&:id)
    end

    def approve
      decided = @content_alert.approve!(by: current_user)

      redirect_to admin_content_alerts_path, notice: decided ? 'Alerte validée : elle partira au prochain passage, entre 9 h et 20 h.' : "Cette alerte n'attendait plus de décision."
    end

    def reject
      decided = @content_alert.reject!(by: current_user)

      redirect_to admin_content_alerts_path, notice: decided ? 'Alerte rejetée.' : "Cette alerte n'attendait plus de décision."
    end

    private

    def set_alert
      @content_alert = ContentAlert.find(params[:id])
    end
  end
end
