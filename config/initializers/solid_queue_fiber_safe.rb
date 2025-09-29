# frozen_string_literal: true

# Patch Solid Queue to work with fiber-based isolation level
# This ensures database connections are properly managed when using:
# config.active_support.isolation_level = :fiber
#
# LOAD ORDER: This file loads AFTER solid_queue_connection_intercept.rb
# The connection intercept patch handles .connection → lease_connection conversion
# This patch handles thread pool → fiber isolation boundary management

Rails.application.config.to_prepare do
  # Only apply patches if fiber isolation is enabled
  if ActiveSupport::IsolatedExecutionState.isolation_level == :fiber
    # Patch the Pool to lease connections per job execution
    SolidQueue::Pool.class_eval do
      def post(execution)
        available_threads.decrement

        Concurrent::Promises.future_on(executor, execution) do |thread_execution|
          # CRITICAL: Each job execution in the thread pool must lease its own connection
          # This prevents connection stickiness across fiber boundaries
          SolidQueue::Record.connection_pool.with_connection do
            wrap_in_app_executor do
              thread_execution.perform
            ensure
              available_threads.increment
              mutex.synchronize { on_idle.try(:call) if idle? }
            end
          end
        end.on_rejection! do |e|
          handle_thread_error(e)
        end
      end
    end

    # Patch AppExecutor to ensure proper connection management
    SolidQueue::AppExecutor.module_eval do
      def wrap_in_app_executor(&block)
        if SolidQueue.app_executor
          # The executor.wrap already handles some connection management,
          # but with fiber isolation we need explicit leasing
          SolidQueue.app_executor.wrap(source: "application.solid_queue") do
            # Ensure connection is leased for this specific executor context
            SolidQueue::Record.connection_pool.with_connection(&block)
          end
        else
          # Fallback: always lease connection even without executor
          SolidQueue::Record.connection_pool.with_connection(&block)
        end
      end
    end

    # Patch Processes::Poller to lease connections for polling operations
    SolidQueue::Processes::Poller.class_eval do
      private

        def run
          if mode.async?
            @thread = Thread.new { polling_loop }
          end
        end

        def polling_loop
          SolidQueue.instrument(:start_process, process: self) do
            run_callbacks(:boot) do
              # Lease connection for the entire polling loop
              SolidQueue::Record.connection_pool.with_connection do
                boot
              end
            end

            loop do
              break if shutting_down?.true?

              wrap_in_app_executor do
                break if shutting_down?.true?

                # Each poll operation leases a connection
                delay = SolidQueue::Record.connection_pool.with_connection do
                  poll
                end

                interruptible_sleep(delay) if delay&.positive?
              end
            end
          end
        rescue Exception => exception
          handle_thread_error(exception)
        ensure
          SolidQueue.instrument(:finish_process, process: self)
        end
    end

    # Patch Processes::Registrable to lease connections for heartbeat
    SolidQueue::Processes::Registrable.module_eval do
      private

        def register
          @process_id = SolidQueue::Record.connection_pool.with_connection do
            SolidQueue::Process.register(**metadata)
          end

          @heartbeat_task = Concurrent::TimerTask.new(execution_interval: SolidQueue.process_heartbeat_interval) do
            # Lease connection for each heartbeat
            SolidQueue::Record.connection_pool.with_connection do
              wrap_in_app_executor { heartbeat }
            end
          end

          @heartbeat_task.execute
        end

        def deregister
          SolidQueue::Record.connection_pool.with_connection do
            SolidQueue::Process.deregister(process_id)
          end
        end

        def heartbeat
          SolidQueue::Process.heartbeat(process_id)
        end
    end

    # Patch Worker to lease connections for claiming executions
    SolidQueue::Worker.class_eval do
      private

        def claim_executions
          with_polling_volume do
            # Lease connection for claiming work
            SolidQueue::Record.connection_pool.with_connection do
              SolidQueue::ReadyExecution.claim(queues, pool.idle_threads, process_id)
            end
          end
        end

        def all_work_completed?
          SolidQueue::Record.connection_pool.with_connection do
            SolidQueue::ReadyExecution.aggregated_count_across(queues).zero?
          end
        end
    end

    # Patch Dispatcher to lease connections for dispatching
    SolidQueue::Dispatcher.class_eval do
      private

        def dispatch_next_batch
          with_polling_volume do
            SolidQueue::Record.connection_pool.with_connection do
              SolidQueue::Job.dispatch_next_batch(batch_size)
            end
          end
        end
    end

    # Patch Supervisor maintenance tasks
    SolidQueue::Supervisor::Maintenance.module_eval do
      private

        def start_maintenance_task
          @maintenance_task = Concurrent::TimerTask.new(run_now: true, execution_interval: SolidQueue.process_alive_threshold) do
            # Lease connection for maintenance operations
            SolidQueue::Record.connection_pool.with_connection do
              wrap_in_app_executor { SolidQueue::Process.prune(excluding: process) }
            end
          end

          @maintenance_task.execute
        end

        def stop_maintenance_task
          @maintenance_task&.shutdown
        end
    end

    # Patch Scheduler for recurring tasks
    SolidQueue::Scheduler::RecurringSchedule.class_eval do
      def load_tasks
        SolidQueue::Record.connection_pool.with_connection do
          wrap_in_app_executor do
            @scheduled_tasks = Concurrent::Hash.new
            recurring_tasks.each { |task| task.load(self) }
          end
        end
      end

      def unload_tasks
        SolidQueue::Record.connection_pool.with_connection do
          scheduled_tasks.each_value(&:unschedule)
          scheduled_tasks.clear
        end
      end
    end

    Rails.logger.info "[Solid Queue] Fiber-safe patches applied for isolation_level = :fiber"
  end
end
