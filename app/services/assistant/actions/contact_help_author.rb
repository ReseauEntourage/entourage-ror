module Assistant
  module Actions
    # Sends a message, in the name of the user, to the author of a request for help that the app shows,
    # as the "Contact" button of the app does (the same private conversation, the same rights). The
    # assistant designates the request by its id and never learns who wrote it: the author is found
    # here, and the answer only holds the id of the message and whether it opened the conversation
    # (nothing that leads back to the author).
    #
    # It is a "first message" of the follow-up of the team: its type is in
    # AssistantAction::FIRST_MESSAGE_TYPES, and counted once, when it opens the conversation.
    class ContactHelpAuthor < Base
      ACTION_TYPE = 'help_request.contact'.freeze

      def initialize user:, help_request:, message:
        super(user: user)
        @help_request = help_request
        @content = message
      end

      def call
        require_param!(@content, 'content')
        # Only text is sent: an object or a list in the JSON is refused, never turned into a text.
        refuse!(400, 'INVALID_PARAMS', 'content must be a text.') unless @content.is_a?(String)
        request = ::Solicitation.active.find_by_id_or_uuid(require_param!(@help_request, 'help request id').to_s) ||
                  refuse!(404, 'NOT_FOUND', 'Help request not found.')
        refuse!(400, 'CANNOT_CONTACT_OWN_REQUEST', 'The user cannot contact the author of their own request.') if request.user_id == user.id

        # The recipient is the author: a blocked, deleted or anonymized author, or one who blocked the user, is
        # refused as an unknown member, so that nothing reveals why (see Base#find_recipient!).
        sent = SendMemberMessage.new(user: user, recipient: request.user, message: @content).call
        outcome(201, { messageId: sent.body[:messageId], firstMessage: sent.body[:firstMessage] }, sent.subject)
      end
    end
  end
end
