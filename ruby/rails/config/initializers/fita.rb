# frozen_string_literal: true

# The initializer the documentation asks for, and nothing more: the rest comes through the Railtie. (NO_INIT and
# NO_USER are only for the tests: without init, and with the automatic user turned off.)
unless ENV["NO_INIT"]
  options = ENV["NO_USER"] ? { capture_user: false } : {}
  Fita.init(key: ENV["FITA_KEY"], service: "api", **options)
end
