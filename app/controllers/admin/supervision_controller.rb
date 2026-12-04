module Admin
  # Supervision pages of the platform, for super admins: one page per source that can
  # fail silently (see app/services/supervision). The emails page is in SuperAdminController.
  class SupervisionController < Admin::BaseController
    PER_PAGE = 50

    layout 'admin_large'

    before_action :authenticate_super_admin!

    def sms
      load_report Supervision::SmsDashboard
    end

    def push
      load_report Supervision::PushDashboard
    end

    def openai
      load_report Supervision::OpenaiDashboard
    end

    private

    def load_report(dashboard, **options)
      @report = dashboard.call(**options)
    rescue Supervision::Error => e
      @error = e.message
    end
  end
end
