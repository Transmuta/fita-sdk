# frozen_string_literal: true

# The initializer the documentation asks for, and nothing more: the rest comes through the Railtie.
Fita.init(key: ENV["FITA_KEY"], service: "jobs")
