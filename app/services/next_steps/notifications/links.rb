module NextSteps
  module Notifications
    # The link of a suggestion in the digest (design.md, decision 5): the public
    # address of the target, straight, so that a phone opens the installed app
    # (universal links are not triggered after a redirect). No token: the link
    # gives access to the suggestion only.
    module Links
      # @return [String]
      def self.for item
        url = case item.kind
        when 'outing', 'action', 'neighborhood', 'post_message' then item.target&.share_url
        when 'content_path' then item.first_resource&.share_url
        # no link opens a given lieu solidaire: the solidarity map
        when 'poi' then "#{ENV['MOBILE_HOST']}/app/map"
        when 'smalltalk' then "#{ENV['MOBILE_HOST']}/app/good-waves"
        when 'become_ambassador' then V1::NextStepSerializer.volunteer_url
        end

        url.presence || home
      end

      def self.home
        "#{ENV['MOBILE_HOST']}/app/"
      end
    end
  end
end
