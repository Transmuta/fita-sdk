# frozen_string_literal: true

module Fita
  # What applies only inside a block (the user of `with_user`, the request, the job), kept in `Fiber[]`: a thread or
  # a fiber created inside it inherits it, and the request next door does not see it.
  module FiberLocal
    module_function

    # Runs the block with `value` in `key`, and puts back what was there before when it ends, even through an error
    # of the app's, which goes on to the caller. The block receives whether it could be stored: a failure here does
    # not keep the app's code from running.
    def with(key, value)
      previous = nil
      entered = false
      begin
        previous = Fiber[key]
        Fiber[key] = value
        entered = true
      rescue *Guard::INTERNAL
        nil
      end
      yield entered
    ensure
      begin
        Fiber[key] = previous if entered
      rescue *Guard::INTERNAL
        nil
      end
    end
  end
end
