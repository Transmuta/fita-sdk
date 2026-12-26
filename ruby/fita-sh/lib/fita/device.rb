# frozen_string_literal: true

module Fita
  # The device in a `User-Agent`, as Fita reads it: the same words Analytics shows and a flag rule by device compares
  # with. The order matters: an iPad says "Mac OS X", and Android says "Linux".
  module Device
    # what is past this is junk or an attack
    MAX = 512
    BOT = %r{bot|crawl|spider|slurp|headless|curl/|wget/|python-requests|go-http-client|httpclient|java/|lighthouse|pingdom|
             uptime|facebookexternalhit}xi

    module_function

    # The device, or `nil` without a `User-Agent`.
    def of(user_agent)
      return nil unless String === user_agent && !user_agent.empty?

      agent = Redact.utf8(user_agent.byteslice(0, MAX))
      mobile = agent.include?("Mobile")
      case agent
      when BOT then "bot"
      when /iPad/ then "tablet"
      when /iPhone|iPod/ then "mobile"
      when /Android/ then mobile ? "mobile" : "tablet"
      when /Windows|CrOS|Macintosh|Mac OS X|Linux|X11/ then "desktop"
      else mobile ? "mobile" : "other"
      end
    end
  end
end
