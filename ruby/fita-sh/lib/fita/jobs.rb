# frozen_string_literal: true

module Fita
  # Jobs: an error in ActiveJob (and with it in GoodJob, Solid Queue, Resque…) or in Sidekiq becomes an error only
  # once, with the job's name, and the job becomes a trace (with `fita-sh-tracing`, when the app does not have the
  # OpenTelemetry instrumentation for that library), which continues the trace of whoever queued it.
  #
  # Nothing here asks for the library: `Fita.init` (and the Railtie, in Rails) hooks what the app has already loaded.
  #
  # - **ActiveJob:** `ActiveJob::Base.execute`, the door through which every adapter delivers the job. A
  #   `perform_now` called by the app itself is left out: its error goes back to the app, which decides. An error the
  #   job handles (`retry_on`, `discard_on`, `rescue_from`) is not an error either; one that runs out of attempts and
  #   goes up is.
  # - **Sidekiq:** a server middleware, and an `error_handler` for what fails outside it (a job class that does not
  #   exist, for example). Each failed attempt is an error.
  # - **GoodJob:** its jobs go through ActiveJob; the app's `GoodJob.on_thread_error` still applies, and Fita gets
  #   what fails in GoodJob's threads before it.
  #
  # The same error does not go twice: Rails (`Rails.error`), Sidekiq and GoodJob see the error ActiveJob has already
  # sent, and stay quiet. An error that `Rails.error` sees first carries the job's name all the same.
  #
  # **A worker that forks per job** (Resque, for example) runs each job in a child process, on the main thread, and
  # leaves with `exit!`, which skips `at_exit`: there, the end of each job waits for the send (up to 2 s). If Fita
  # does not respond, the next wait only happens again after a minute.
  module Jobs
    Context = Struct.new(:name, :id, :queue, :mechanism)

    KEY = :__fita_sh_job
    # where the job's data keeps the trace of whoever queued it
    TRACE = "fita_trace"
    FLUSH_WAIT = 2.0

    @installed = {}
    @lock = Thread::Mutex.new
    @failed_flush_at = nil

    class << self
      # The job running now, or `nil`.
      def current
        Fiber[KEY]
      rescue StandardError
        nil
      end

      # Runs the block (the job) as the job `name`. An error that goes up is sent to Fita and goes on to the caller, as
      # it would without it. `instrumentation` is the name of the OpenTelemetry instrumentation that, when installed,
      # already traces the job. `carrier` is the trace of whoever queued it (`with_trace`).
      def run(client, name:, id: nil, queue: nil, mechanism: "job", instrumentation: nil, trace: true, carrier: nil,
              &block)
        # the error goes to Fita inside the job's span, so that it carries its trace
        job = lambda do
          block.call
        rescue Exception => e # rubocop:disable Lint/RescueException -- only looks: the error goes on to the worker
          client.capture_unhandled(e, mechanism: mechanism) if Errors.crash?(e)
          raise
        end
        begin
          client.around_context(job: true) do
            FiberLocal.with(KEY, Context.new(text(name), text(id), text(queue), mechanism)) do |entered|
              trace && entered ? traced(name, id, queue, mechanism, instrumentation, carrier, &job) : job.call
            end
          end
        ensure
          finished(client)
        end
      end

      # Puts the current trace on the data of a job on its way to the queue, for the job to continue it.
      def with_trace(data)
        carrier = Bridge.traced(&:carrier)
        data[TRACE] = carrier if carrier && Hash === data && !data.frozen?
        data
      rescue StandardError
        data
      end

      # What Fita puts on an error from inside a job.
      def describe(context)
        fields = { "job" => context.name }
        fields["job_id"] = context.id if context.id
        fields["queue"] = context.queue if context.queue
        fields
      end

      # Hooks what the app has already loaded. Calling it again does not hook twice.
      def install(client)
        active_job
        sidekiq(client)
        good_job
      rescue StandardError
        nil
      end

      # ActiveJob, now or when the app loads it.
      def active_job
        if defined?(::ActiveSupport) && ::ActiveSupport.respond_to?(:on_load)
          once(:active_job_hook) do
            ::ActiveSupport.on_load(:active_job) { Fita::Jobs.patch_active_job(self) }
          end
        elsif defined?(::ActiveJob::Base)
          patch_active_job(::ActiveJob::Base)
        end
      end

      def patch_active_job(base)
        return unless base.respond_to?(:execute)

        once(:active_job) do
          base.singleton_class.prepend(ActiveJobHook)
          base.prepend(ActiveJobTrace)
        end
      rescue StandardError
        nil
      end

      # The `configure_server` block only runs in the Sidekiq worker, not in the process that enqueues.
      def sidekiq(client)
        return unless defined?(::Sidekiq) && ::Sidekiq.respond_to?(:configure_server)

        once(:sidekiq) do
          # a job may be queued from the app and from another job
          %i[configure_client configure_server].each do |side|
            next unless ::Sidekiq.respond_to?(side)

            ::Sidekiq.public_send(side) do |config|
              config.client_middleware { |chain| chain.add(SidekiqTrace) }
            rescue StandardError
              nil
            end
          end
          ::Sidekiq.configure_server do |config|
            config.server_middleware { |chain| chain.add(SidekiqMiddleware) }
            config.error_handlers << SidekiqErrorHandler.new(client) if config.respond_to?(:error_handlers)
          rescue StandardError
            nil
          end
        end
      end

      def good_job
        return unless defined?(::GoodJob) && ::GoodJob.respond_to?(:_on_thread_error)

        once(:good_job) { ::GoodJob.singleton_class.prepend(GoodJobHook) }
      end

      private

      def once(name)
        go = @lock.synchronize { @installed[name] ? false : (@installed[name] = true) }
        yield if go
      end

      def text(value)
        return nil if value.nil?

        s = value.to_s
        s.empty? ? nil : s[0, 200]
      rescue StandardError
        nil
      end

      # The job's trace, through the tracing package, when the library's OpenTelemetry instrumentation is not
      # installed.
      def traced(name, id, queue, mechanism, instrumentation, carrier, &)
        Bridge.around(:around_job, name: text(name), id: text(id), queue: text(queue), system: mechanism,
                                   instrumentation: instrumentation, carrier: carrier, &)
      end

      # In the child process of a worker that forks per job, the end of the job waits for the send.
      def finished(client)
        return unless ForkHook.forked? && Thread.current.equal?(Thread.main) && client.started?

        last = @failed_flush_at
        return if last && last > Transport.monotonic - 60.0

        @failed_flush_at = client.flush(FLUSH_WAIT) ? nil : Transport.monotonic
      rescue StandardError
        nil
      end
    end

    # In front of `ActiveJob::Base.execute`.
    module ActiveJobHook
      def execute(job_data, *rest, **kw)
        data = job_data.is_a?(Hash) ? job_data : {}
        Jobs.run(Fita.client, name: data["job_class"] || name, id: data["job_id"], queue: data["queue_name"],
                              mechanism: "active_job", instrumentation: "OpenTelemetry::Instrumentation::ActiveJob",
                              carrier: data[TRACE]) do
          super
        end
      end
    end

    # In front of `ActiveJob::Base#serialize`, which writes the job to the queue. ActiveJob does not read what it does not
    # know in the job's data.
    module ActiveJobTrace
      def serialize = Jobs.with_trace(super)
    end

    # Sidekiq's client middleware. An ActiveJob job already carries its trace.
    class SidekiqTrace
      def call(_job, job_hash, _queue, _redis = nil)
        Jobs.with_trace(job_hash) unless job_hash["wrapped"]
        yield
      end
    end

    # Sidekiq's server middleware. An ActiveJob job that Sidekiq runs (`JobWrapper`) carries its own job's name, and
    # the trace is left to ActiveJob.
    class SidekiqMiddleware
      def call(_job, job_hash, queue, &)
        hash = job_hash.is_a?(Hash) ? job_hash : {}
        wrapped = hash["wrapped"]
        Jobs.run(Fita.client, name: wrapped || hash["class"], id: hash["jid"], queue: queue, mechanism: "sidekiq",
                              instrumentation: "OpenTelemetry::Instrumentation::Sidekiq", trace: wrapped.nil?,
                              carrier: hash[TRACE], &)
      end
    end

    # What Sidekiq sees failing outside the middleware. What the middleware has already sent does not go again.
    class SidekiqErrorHandler
      def initialize(client)
        @client = client
      end

      def call(error, context = nil, *_rest)
        job = context.is_a?(Hash) ? context[:job] || context["job"] : nil
        if job.is_a?(Hash) && Jobs.current.nil?
          name = job["wrapped"] || job["class"]
          Jobs.run(@client, name: name, id: job["jid"], queue: job["queue"], mechanism: "sidekiq", trace: false) do
            @client.capture_unhandled(error, mechanism: "sidekiq")
          end
        else
          @client.capture_unhandled(error, mechanism: "sidekiq")
        end
      rescue StandardError
        nil
      end
    end

    # In front of `GoodJob._on_thread_error`, which calls the app's `on_thread_error`.
    module GoodJobHook
      def _on_thread_error(exception, *rest, **kw)
        begin
          Fita.client.capture_unhandled(exception, mechanism: "good_job")
        rescue StandardError
          nil
        end
        super
      end
    end
  end
end
