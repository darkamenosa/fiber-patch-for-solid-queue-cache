# frozen_string_literal: true

# EXPERIMENTAL: Patch Solid Queue to work with permanent_connection_checkout = :disallowed
# This intercepts ALL .connection calls in Solid Queue and replaces them with lease_connection
#
# WARNING: This is highly experimental and may break with Solid Queue updates

Rails.application.config.to_prepare do
  # Only patch if permanent_connection_checkout is set to :disallowed
  if Rails.application.config.active_record.permanent_connection_checkout == :disallowed
    SolidQueue::Record.class_eval do
      # Override class-level .connection method
      class << self
        # Store original connection method before we override it
        unless method_defined?(:original_connection)
          alias_method :original_connection, :connection
        end

        # Intercept all .connection calls and use lease_connection instead
        def connection
          # For read-only operations (schema checks, supports checks, etc.)
          # we can safely use lease_connection
          lease_connection
        end
      end
    end

    # Patch specific model class methods that use connection in ways that need special handling
    # These methods perform database operations that span multiple queries

    SolidQueue::RecurringTask.singleton_class.class_eval do
      # Override create_or_update_all to wrap in with_connection
      def create_or_update_all(tasks)
        connection_pool.with_connection do
          if lease_connection.supports_insert_conflict_target?
            upsert_all tasks.map(&:attributes_for_upsert), unique_by: :key
          else
            upsert_all tasks.map(&:attributes_for_upsert)
          end
        end
      end
    end

    SolidQueue::Semaphore.singleton_class.class_eval do
      # Override create_unique_by to wrap in with_connection
      def create_unique_by(attributes)
        connection_pool.with_connection do
          if lease_connection.supports_insert_conflict_target?
            insert({ **attributes }, unique_by: :key).any?
          else
            create!(**attributes)
          end
        end
      rescue ActiveRecord::RecordNotUnique
        false
      end
    end

    SolidQueue::RecurringExecution.singleton_class.class_eval do
      # Override create_or_insert! to wrap in with_connection
      def create_or_insert!(**attributes)
        connection_pool.with_connection do
          if lease_connection.supports_insert_conflict_target?
            unless insert(attributes, unique_by: [ :task_key, :run_at ]).any?
              raise AlreadyRecorded
            end
          else
            create!(**attributes)
          end
        end
      rescue ActiveRecord::RecordNotUnique
        raise AlreadyRecorded
      end
    end

    # Patch FailedExecution instance method
    SolidQueue::FailedExecution.class_eval do
      private

        def determine_backtrace_size_limit
          # Wrap schema cache access in connection lease
          self.class.connection_pool.with_connection do
            column = self.class.lease_connection.schema_cache.columns_hash(self.class.table_name)["error"]
            if column.limit.present?
              column.limit - exception_class_name.bytesize - exception_message.bytesize - JSON_OVERHEAD
            end
          end
        end
    end

    Rails.logger.info "[Solid Queue] Connection interception patches applied for permanent_connection_checkout = :disallowed"
    Rails.logger.warn "[Solid Queue] These patches are EXPERIMENTAL and may break with gem updates!"
  end
end
