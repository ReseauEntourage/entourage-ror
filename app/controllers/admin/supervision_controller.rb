module Admin
  # Supervision pages of the platform, for super admins: one page per source that can
  # fail silently (see app/services/supervision). The emails page is in SuperAdminController.
  class SupervisionController < Admin::BaseController
    PER_PAGE = 50

    layout 'admin_large'

    before_action :authenticate_super_admin!

    # What needs an action, over every other page
    def overview
      @report = Supervision::Overview.call
    end

    # Recomputes the synthesis now, instead of waiting for the snapshot to expire
    def refresh_overview
      Supervision::Overview.call(refresh: true)

      redirect_to admin_supervision_overview_path
    end

    def sms
      load_report Supervision::SmsDashboard
    end

    def push
      load_report Supervision::PushDashboard
    end

    def openai
      load_report Supervision::OpenaiDashboard
    end

    def translations
      load_report Supervision::TranslationsDashboard
      @probe = flash[:probe]
    end

    # A live test of the translation service (an outgoing request, hence not automatic)
    def translations_probe
      probe = Supervision::TranslationsDashboard.probe

      redirect_to admin_supervision_translations_path,
                  flash: { probe: { 'state' => probe.state.to_s, 'message' => probe.message, 'translated' => probe.translated } }
    end

    def salesforce
      load_report Supervision::SalesforceDashboard

      @type = params[:type].presence
      @failures = SalesforceSyncFailure.recent
      @failures = @failures.where(record_type: @type) if @type
      @failures = @failures.page(params[:page]).per(PER_PAGE)
    end

    def activity
      load_report Supervision::ActivityDashboard
    end

    def requests
      @kind = params[:kind].presence
      load_report Supervision::RequestsDashboard, kind: @kind
    end

    def database
      load_report Supervision::DatabaseDashboard
    end

    private

    def load_report(dashboard, **options)
      @report = dashboard.call(**options)
    rescue Supervision::Error => e
      @error = e.message
    end
  end
end
