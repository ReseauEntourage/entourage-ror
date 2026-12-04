module Admin
  class SuperAdminController < Admin::BaseController
    PER_PAGE = 50
    EMAILS_DAYS = [1, 3, 7, 14].freeze # reading the Mailjet messages is slow: keep the default small
    EMAILS_DAYS_DEFAULT = 3

    layout 'admin_large'

    before_action :authenticate_super_admin!

    def soliguide
      @pois = []
      @poi = nil

      params[:latitude] ||= PoiServices::Soliguide::PARIS[:latitude]
      params[:longitude] ||= PoiServices::Soliguide::PARIS[:longitude]

      soliguide = PoiServices::Soliguide.new(soliguide_params)
      @pois = PoiServices::SoliguideIndex.post(soliguide.query_params)
    end

    def soliguide_show
      @poi = PoiServices::SoliguideShow.get(params[:id][1..], current_user.lang)
    end

    def testings
    end

    # Did the emails sent by the platform really leave? (read from the Mailjet API)
    def emails
      @days = EMAILS_DAYS.include?(params[:days].to_i) ? params[:days].to_i : EMAILS_DAYS_DEFAULT

      begin
        result = MailjetDashboardService.call(days: @days, refresh: params[:refresh] == '1')
        @truncated = result.truncated
        @fetched_at = result.fetched_at
        @since = result.since
        @rows = result.rows
      rescue MailjetDashboardService::Error => e
        @rows = []
        @error = e.message
      end
    end

    private

    def soliguide_params
      params.permit(:limit, :latitude, :longitude, :distance, :category_ids, :query)
    end
  end
end
