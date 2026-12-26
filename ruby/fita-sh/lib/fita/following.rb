# frozen_string_literal: true

module Fita
  # What a block may give back before its work is over: a `Thread`, or a concurrent-ruby future (`Concurrent::Promises`).
  # `with_user`, `with_fields`, `span` and `with_heartbeat` follow it to the end. Anything else is the block's result, given
  # back as it is: the SDK does not run a lazy query (an `ActiveRecord::Relation`) or an enumerator for the app.
  module Following
    module_function

    # Is it work that ends on its own time, even if it already has?
    def work?(value) = Thread === value || future?(value)

    # Is there still work going on?
    def pending?(value)
      case value
      when Thread then value.alive?
      else future?(value) && !value.resolved?
      end
    rescue *Guard::INTERNAL
      false
    end

    # Calls the block with the error, or `nil`, when `value` ends. The caller keeps `value` as it was.
    def follow(value)
      if Thread === value
        Transport.background("fita-follow") do
          error = begin
            value.join
            nil
          rescue Exception => e # rubocop:disable Lint/RescueException -- the thread's error, which stays with it
            e
          end
          yield error
        end
      else
        value.on_resolution! { |fulfilled, _, reason| yield(fulfilled ? nil : reason) }
      end
    end

    def future?(value)
      defined?(::Concurrent::Promises::Future) && ::Concurrent::Promises::Future === value
    end
  end
end
