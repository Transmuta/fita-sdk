# frozen_string_literal: true

module Fita
  # The handler of an AWS Lambda function (or of any platform that freezes the process between calls):
  #
  #   Fita.init(service: "billing")
  #
  #   class Billing
  #     define_singleton_method(:handler, &Fita::Lambda.wrap_handler { |event:, context:| charge(event) })
  #   end
  #
  # The process can be frozen as soon as the handler returns, with the queue still in memory: the wrapped handler waits up
  # to 2 s for what the invocation sent to reach Fita. Each invocation is a request of its own (its logs and steps go with
  # its error), and an error that escapes goes as unhandled and is raised again, as if Fita were not there.
  module Lambda
    FLUSH_WAIT = 2.0

    module_function

    # The handler (the block, or anything with `call`) with Fita around it, as a lambda with the same arguments.
    def wrap_handler(handler = nil, client: Fita.client, &block)
      handler ||= block
      raise ArgumentError, "wrap_handler needs the handler, as a block or an object with call" unless handler.respond_to?(:call)

      lambda do |*args, **kw|
        client.around_context do
          handler.call(*args, **kw)
        rescue Exception => e # rubocop:disable Lint/RescueException -- only looks: the error goes on to Lambda
          client.capture_unhandled(e, mechanism: "aws-lambda") if Errors.crash?(e)
          raise
        end
      ensure
        client.flush(FLUSH_WAIT)
      end
    end
  end
end
