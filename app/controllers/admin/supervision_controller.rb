module Admin
  # Supervision pages of the platform, for super admins: one page per source that can
  # fail silently (see app/services/supervision). The emails page is in SuperAdminController.
  #
  # No page computes its analysis: it shows the last snapshot (Supervision::Snapshot), and asks
  # for a new one, computed in the background, when it is missing or due. Each page ends with the
  # evolution of its indicators (Supervision::History), day by day, or hour by hour with
  # ?historique=heure.
  class SupervisionController < Admin::BaseController
    PER_PAGE = 50

    layout 'admin_large'

    before_action :authenticate_super_admin!

    # What needs an action, over every other page
    def overview
      @report = Supervision::Overview.call(request: true)
    end

    # The evolution of the indicators of every page, day by day
    def history
      @histories = Supervision::Overview::SOURCES.filter_map do |key, title, path_helper|
        next unless Supervision::History.sources.include?(key)

        [key, title, public_send(path_helper), history_for(key)]
      end
    end

    # Asks for a new snapshot of one analysis (params[:source]) or of all of them, computed in the
    # background (the page shows it once it is there), then goes back to the page.
    def refresh
      source = Supervision::Snapshot.keys.find { |key| key.to_s == params[:source] }

      (source ? [source] : Supervision::Snapshot.keys).each { |key| Supervision::Snapshot.request(key) }

      redirect_to source ? source_path(source) : admin_supervision_overview_path
    end

    def sms
      load_snapshot :sms
    end

    def push
      load_snapshot :push
    end

    def openai
      load_snapshot :openai
    end

    def translations
      load_snapshot :translations
      @probe = flash[:probe]
    end

    # A live test of the translation service (an outgoing request, hence not automatic)
    def translations_probe
      probe = Supervision::TranslationsDashboard.probe

      redirect_to admin_supervision_translations_path,
                  flash: { probe: { 'state' => probe.state.to_s, 'message' => probe.message, 'translated' => probe.translated } }
    end

    def salesforce
      load_snapshot :salesforce

      @type = params[:type].presence
      @failures = SalesforceSyncFailure.recent
      @failures = @failures.where(record_type: @type) if @type
      @failures = @failures.page(params[:page]).per(PER_PAGE)
    end

    def activity
      load_snapshot :activity
    end

    # Read when opened: Redis only, no database query
    def requests
      @kind = params[:kind].presence
      @report = Supervision::RequestsDashboard.call(kind: @kind)
      @history = history_for(:requests)
    end

    def database
      load_snapshot :database
    end

    private

    def load_snapshot(key)
      @entry = Supervision::Snapshot.fetch(key)
      @report = @entry.result
      @history = history_for(key)
    end

    # by hour when asked for (and when the page has indicators by hour), by day otherwise
    def history_for(key)
      Supervision::History.for(key, by: params[:historique] == 'heure' ? :hour : :day)
    end

    def source_path(key)
      path_helper = Supervision::Overview::SOURCES.find { |source| source.first == key }[2]
      public_send(path_helper)
    end
  end
end
