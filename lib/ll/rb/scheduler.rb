# frozen_string_literal: true

module LL
  module RB
    class IntervalScheduler
      def initialize
        @tasks = []
        @threads = []
        @running = false
        @mutex = Mutex.new
        @lifecycle_mutex = Mutex.new
        @condition = ConditionVariable.new
      end

      # Invalid intervals and non-callable callbacks are ignored.
      def add(every_seconds, callback = nil, &block)
        run = callback || block
        return self unless every_seconds.is_a?(Numeric) && every_seconds.finite? && every_seconds.positive? && run.respond_to?(:call)

        @mutex.synchronize { @tasks << [every_seconds.to_f, run] }
        self
      end

      # Returns false if already running. Callbacks first run after one interval.
      def start
        @lifecycle_mutex.synchronize do
          @mutex.synchronize do
            return false if @running

            @running = true
            @threads = @tasks.map do |interval, callback|
              Thread.new { run_task(interval, callback) }
            end
          end
        end
        true
      end

      # Signals the task threads and joins them, including callbacks already running.
      def stop
        @lifecycle_mutex.synchronize do
          threads = @mutex.synchronize do
            @running = false
            @condition.broadcast
            @threads
          end
          threads.each(&:join)
          @mutex.synchronize { @threads = [] }
        end
        self
      end

      def running?
        @mutex.synchronize { @running }
      end

      private

      def run_task(interval, callback)
        loop do
          should_stop = @mutex.synchronize do
            @condition.wait(@mutex, interval) if @running
            !@running
          end
          break if should_stop

          begin
            callback.call
          rescue StandardError
            # Keep this task alive after a callback error, like the canonical loop.
          end
        end
      end
    end
  end
end
