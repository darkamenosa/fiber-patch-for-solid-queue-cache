# frozen_string_literal: true

# Patch Solid Cache to work with fiber-based isolation level
# This ensures database connections are properly managed when using:
# config.active_support.isolation_level = :fiber
#
# NOTE: This patch is COMPATIBLE with permanent_connection_checkout = :disallowed
# because all database operations use explicit with_connection blocks.

Rails.application.config.to_prepare do
  # Only apply patches if fiber isolation is enabled
  if ActiveSupport::IsolatedExecutionState.isolation_level == :fiber
    SolidCache::Store.class_eval do
      private

        # Override the async method to properly lease connections per operation
        def async(&block)
          # Capture current shard in the calling fiber
          current_shard = SolidCache::Entry.current_shard

          @background << lambda do
            # Each async operation leases its own connection
            # This prevents connection stickiness across fiber boundaries
            SolidCache::Record.connection_pool.with_connection do
              wrap_in_rails_executor do
                connections.with(current_shard) do
                  setup_instrumentation(&block)
                end
              end
            end
          rescue StandardError => exception
            error_handler&.call(method: :async, exception: exception, returning: nil)
          end
        end

        # Override execute to ensure synchronous operations also lease properly
        def execute(async_mode, &block)
          if async_mode
            async(&block)
          else
            # Synchronous operations should also explicitly lease connections
            # to maintain consistency with fiber isolation
            SolidCache::Record.connection_pool.with_connection do
              setup_instrumentation(&block)
            end
          end
        end
    end

    # Patch Record class to handle IsolatedExecutionState correctly
    SolidCache::Record.singleton_class.class_eval do
      # Override with_instrumenter to work with fiber isolation
      def with_instrumenter(instrumenter, &block)
        if connection.respond_to?(:with_instrumenter)
          connection.with_instrumenter(instrumenter, &block)
        else
          # Wrap in connection lease to ensure state is properly isolated per fiber
          connection_pool.with_connection do
            begin
              old_instrumenter = ActiveSupport::IsolatedExecutionState[:active_record_instrumenter]
              ActiveSupport::IsolatedExecutionState[:active_record_instrumenter] = instrumenter
              block.call
            ensure
              ActiveSupport::IsolatedExecutionState[:active_record_instrumenter] = old_instrumenter
            end
          end
        end
      end

      # Override with_shard to ensure proper connection leasing
      def with_shard(shard, &block)
        if shard && SolidCache.configuration.sharded?
          # Use with_connection to prevent permanent checkout across fibers
          connection_pool.with_connection do
            connected_to(shard: shard, role: default_role, prevent_writes: false, &block)
          end
        else
          connection_pool.with_connection(&block)
        end
      end

      # Override each_shard to lease connections per shard operation
      def each_shard(&block)
        return to_enum(:each_shard) unless block_given?

        if SolidCache.configuration.sharded?
          SolidCache.configuration.shard_keys.each do |shard|
            with_shard(shard, &block)
          end
        else
          connection_pool.with_connection(&block)
        end
      end
    end

    Rails.logger.info "[Solid Cache] Fiber-safe patches applied for isolation_level = :fiber"
  end
end
