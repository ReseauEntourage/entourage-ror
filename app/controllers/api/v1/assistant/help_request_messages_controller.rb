module Api
  module V1
    module Assistant
      # A message to the author of a request for help, in the name of the user. The request is designated by
      # its id: the author is never given to the assistant.
      class HelpRequestMessagesController < ActionsController
        def deliver
          attributes = { help_request: params[:id], message: params[:message] }

          run_action(::Assistant::Actions::ContactHelpAuthor::ACTION_TYPE, attributes) do
            ::Assistant::Actions::ContactHelpAuthor.new(user: assistant_user, **attributes).call
          end
        end
      end
    end
  end
end
