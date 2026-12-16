module Api
  module V1
    module Users
      class CircleController < Api::V1::BaseController
        before_action :set_user

        # GET /api/v1/users/:user_id/circle
        # The people within reach of the user, in three clouds: close, events, groups.
        def show
          circle = ::UserServices::CircleFinder.new(@user, limit: params[:limit] || ::UserServices::CircleFinder::DEFAULT_LIMIT).call

          render json: {
            circle: {
              close: serialize(circle.close),
              events: serialize(circle.events),
              groups: serialize(circle.groups),
              counts: circle.counts
            }
          }
        end

        private

        def set_user
          @user = if params[:user_id] == 'me'
            current_user
          else
            User.find_by_id_or_uuid!(params[:user_id])
          end
          raise ActiveRecord::RecordNotFound unless @user == current_user
        end

        def serialize(users)
          ActiveModelSerializers::SerializableResource.new(users, each_serializer: ::V1::Users::BasicSerializer, root: false).as_json
        end
      end
    end
  end
end
