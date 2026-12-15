module Api
  module V1
    module Assistant
      # Requests for help close to a place, and one request by its id.
      class HelpRequestsController < BaseController
        LIMIT = 10

        def search
          finder_params = search_params
          return if finder_params.nil?

          records = finder_for(finder_params).find_all.limit(LIMIT).to_a
          render json: { items: records.map { |action| ::Assistant::Presenters::HelpItem.new(action).as_json } }
        end

        # One request that the app shows to a member: its id, title and category, never its author nor its text.
        def read
          action = ::Solicitation.active.find_by_id_or_uuid(params[:id].to_s)
          return render_error(code: 'NOT_FOUND', message: 'Help request not found.', status: :not_found) if action.nil?

          render json: ::Assistant::Presenters::HelpItem.new(action).as_json
        end

        private

        def finder_for params
          ::SolicitationServices::Finder.new(assistant_user, params)
        end

        def search_params
          coordinates = coordinates_for_city(params[:city])
          return if coordinates.nil?

          ActionController::Parameters.new({ section_list: params[:category].to_s.presence }.merge(coordinates)).permit!
        end
      end
    end
  end
end
