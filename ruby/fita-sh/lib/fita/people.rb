# frozen_string_literal: true

module Fita
  # The automatic user: inside a request that goes through `Fita::Rack`, the logged-in user becomes `with_user`
  # automatically, only with the id (never the name or the email).
  #
  # - **Warden and Devise:** Devise's `current_user` is `warden.authenticate`, and Warden tells (`after_set_user`) when
  #   the user enters the request, whether from a login or from the session. `logout` removes the user.
  # - **Rails 8's `Current.user`** (the authentication generator): `Current.user`, or the `user_id` of
  #   `Current.session`, read without going to the database.
  #
  # The SDK never queries the database: the user only shows up when the app has already loaded it. A `Fita.with_user`
  # in the code wins over the automatic one, and the user ends along with the request.
  # `Fita.init(capture_user: false)` turns this off.
  module People
    # The automatic user of a request.
    Request = Struct.new(:env, :id, :scope)

    @installed = false
    @lock = Thread::Mutex.new

    class << self
      # Hooks Warden's notice, if the app has loaded it. Calling it again does not hook twice.
      def install
        return unless defined?(::Warden::Manager) && ::Warden::Manager.respond_to?(:after_set_user)

        first = @lock.synchronize do
          next false if @installed

          @installed = true
        end
        return unless first

        ::Warden::Manager.after_set_user do |user, auth, _opts|
          People.seen(user, auth)
        end
        ::Warden::Manager.before_logout do |_user, auth, _opts|
          People.seen(nil, auth)
        end
      rescue StandardError
        nil
      end

      # Warden told who the user of the request of `auth` is (`nil`, when they logged out).
      def seen(user, auth)
        env = auth.respond_to?(:env) ? auth.env : nil
        Fita.client.person_seen(env, user.nil? ? nil : id_of(user))
      rescue StandardError
        nil
      end

      # The user's id, and nothing else about them.
      def id_of(user)
        return nil unless user.respond_to?(:id)

        id = user.id
        id&.to_s
      rescue StandardError
        nil
      end

      # Rails 8's `Current`, without loading the class (if the app has not loaded it, it has no user) and without going
      # to the database: the `user` that is already there, or the session's `user_id`.
      def from_current
        return nil unless defined?(::ActiveSupport::CurrentAttributes)
        return nil unless Object.const_defined?(:Current, false) && !Object.autoload?(:Current)

        current = Object.const_get(:Current, false)
        return nil unless current.is_a?(Class) && current < ::ActiveSupport::CurrentAttributes

        attrs = current.instance.attributes
        return nil unless attrs.is_a?(Hash)

        user = attrs[:user]
        return id_of(user) unless user.nil?

        session = attrs[:session]
        return nil unless session.respond_to?(:user_id)

        id = session.user_id
        id&.to_s
      rescue StandardError
        nil
      end
    end
  end
end
