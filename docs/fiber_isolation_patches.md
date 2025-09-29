# Fiber Isolation Patches for Solid Queue & Solid Cache

## Overview

This application uses `config.active_support.isolation_level = :fiber` for better concurrency management. However, both Solid Queue and Solid Cache use thread-based concurrency (`Concurrent::ThreadPoolExecutor`), which creates a boundary mismatch with fiber isolation.

**The patches in this directory ensure database connections are properly managed across thread/fiber boundaries.**

## What Was Changed

### 1. Solid Queue Connection Intercept (EXPERIMENTAL)
**File:** `config/initializers/solid_queue_connection_intercept.rb`

**Purpose:** Allows Solid Queue to work with `permanent_connection_checkout = :disallowed`

**Changes:**
- **Intercepts ALL `.connection` calls** at the `SolidQueue::Record` level
- **Replaces** `.connection` with `.lease_connection` automatically
- **Patches specific model methods** that need `with_connection` wrappers:
  - `RecurringTask.create_or_update_all`
  - `Semaphore.create_unique_by`
  - `RecurringExecution.create_or_insert!`
  - `FailedExecution#determine_backtrace_size_limit`

**Why:** Solid Queue's internal model code calls `.connection` directly in ~4 locations. With `permanent_connection_checkout = :disallowed`, Rails raises an exception. This patch intercepts those calls and converts them to use `lease_connection`.

**⚠️ WARNING:** This is **HIGHLY EXPERIMENTAL**. It:
- Overrides core ActiveRecord methods
- May break with any Solid Queue update
- Could have unexpected side effects
- Has not been tested by gem maintainers

**Only activates when:** `config.active_record.permanent_connection_checkout == :disallowed`

### 2. Solid Cache Fiber-Safe Patches
**File:** `config/initializers/solid_cache_fiber_safe.rb`

**Changes:**
- **`async` method**: Wraps background thread operations in `connection_pool.with_connection` to explicitly lease connections per async operation
- **`execute` method**: Ensures synchronous operations also lease connections explicitly
- **`with_instrumenter`**: Wraps IsolatedExecutionState access in connection leasing to prevent state leakage
- **`with_shard`**: Ensures shard switching properly leases connections
- **`each_shard`**: Leases connections per shard iteration

**Why:** Solid Cache's background thread pool (`Concurrent::FixedThreadPool`) runs in threads that cross fiber boundaries. Without explicit leasing, connections can become "sticky" to threads instead of fibers, causing connection pool exhaustion.

**Compatible with** `permanent_connection_checkout = :disallowed` because all operations use explicit `with_connection` blocks.

### 3. Solid Queue Fiber-Safe Patches
**File:** `config/initializers/solid_queue_fiber_safe.rb`

**Purpose:** Handles thread pool → fiber isolation boundary management

**Changes:**
- **`Pool#post`**: Wraps job execution in thread pool with `connection_pool.with_connection`
- **`AppExecutor#wrap_in_app_executor`**: Adds explicit connection leasing inside executor wrap
- **`Processes::Poller#polling_loop`**: Leases connections for polling operations
- **`Processes::Registrable`**: Leases connections for heartbeat and registration
- **`Worker#claim_executions`**: Wraps job claiming in connection lease
- **`Dispatcher#dispatch_next_batch`**: Leases connections for dispatching
- **`Supervisor::Maintenance`**: Wraps maintenance tasks in connection leasing
- **`Scheduler::RecurringSchedule`**: Leases connections for recurring task management

**Why:** Solid Queue uses multiple thread pools (workers, dispatcher, scheduler, supervisor) that all need to access the database from threads. With fiber isolation, each thread needs to explicitly lease connections.

**Works with connection intercept:** The fiber-safe patches handle thread→fiber boundaries, while the connection intercept patches handle `.connection` → `lease_connection` conversion.

### 4. Database Pool Configuration
**File:** `config/database.yml`

**Changes:**
- **Cache database pool**: Increased from 5 to 10 connections
- **Queue database pool**: Increased from 5 to 15 (development) / 20 (production)

**Why:** With explicit connection leasing (`with_connection`), connections are held for shorter durations but requested more frequently. Larger pools prevent connection exhaustion.

**Formula for Queue pool size:**
```
(worker_threads + 2) * worker_processes + dispatcher + scheduler + supervisor + buffer
= (3 + 2) * 1 + 2 + 2 + 2 + 3 = 14 ≈ 15-20
```

## Patching Strategy: Two-Layer Approach

The patches use a **two-layer strategy** to handle both fiber isolation AND permanent connection checkout restrictions:

### Layer 1: Connection Intercept (for `:disallowed`)
**File:** `solid_queue_connection_intercept.rb` (loads first, alphabetically)

```ruby
# Intercepts .connection at the model level
SolidQueue::Record.connection  # → automatically uses lease_connection
```

**Handles:**
- Solid Queue's internal `.connection` calls in model code
- Only activates when `permanent_connection_checkout = :disallowed`

### Layer 2: Fiber-Safe Boundaries (for `:fiber`)
**Files:** `solid_cache_fiber_safe.rb`, `solid_queue_fiber_safe.rb`

```ruby
# Wraps thread pool operations in with_connection
Concurrent::ThreadPoolExecutor.post do
  connection_pool.with_connection do
    # Job execution
  end
end
```

**Handles:**
- Thread pools crossing fiber boundaries
- Always activates when `isolation_level = :fiber`

### Load Order
Rails initializers load **alphabetically**:
1. `solid_cache_fiber_safe.rb` (c before q)
2. `solid_queue_connection_intercept.rb` (before f in fiber_safe)
3. `solid_queue_fiber_safe.rb`

The connection intercept must load BEFORE fiber-safe patches so that `.connection` is already intercepted when the fiber patches activate.

## How It Works

### Connection Leasing Pattern

**Before patches (thread isolation):**
```ruby
# Thread-sticky connection (automatic)
SolidQueue::Job.find(id)  # Connection stays with thread
```

**After patches (fiber isolation):**
```ruby
# Explicit connection lease per operation
SolidQueue::Record.connection_pool.with_connection do
  SolidQueue::Job.find(id)  # Connection leased, then returned
end
```

### Thread + Fiber Boundary

```
Web Request (Fiber A)
  ├─ Cache write operation
  └─ Spawns Background Thread
      └─ with_connection do
          └─ Database operation (leases NEW connection)
          └─ Connection released
      end

Job Execution (Fiber B)
  ├─ Worker thread picks up job
  └─ with_connection do
      └─ Job.perform (leases connection)
      └─ Connection released
  end
```

## Important Warnings

### ⚠️ Connection Intercept Is HIGHLY Experimental

The `solid_queue_connection_intercept.rb` patch is **EXTREMELY RISKY**. It:
- **Overrides core ActiveRecord methods** (`connection`, `lease_connection`)
- **Monkey-patches internal Solid Queue code** at the model class level
- **May break silently** with any Solid Queue gem update
- **Could cause data corruption** if connection handling is incorrect
- **Has NOT been tested** by Solid Queue maintainers or in production
- **May have subtle race conditions** not caught in development

**Use at your own risk!** This is an experimental exploration of possibility, not a production-ready solution.

### ⚠️ Fiber-Safe Patches Are Experimental

These patches are **custom modifications** to third-party gems. They:
- **Override internal methods** that may change in future gem versions
- **Have not been extensively tested** by the gem maintainers
- **May have edge cases** not covered by the patches

### ⚠️ Performance Implications

Explicit connection leasing has trade-offs:
- ✅ **Better:** Prevents connection exhaustion and stickiness
- ✅ **Better:** More predictable behavior with fiber isolation
- ❌ **Slower:** More connection checkout/checkin overhead
- ❌ **Higher:** Requires larger connection pools

### ⚠️ Memory Considerations

Rails 7.2 had a memory leak with fiber isolation (Issue #52617). While fixed in Rails 8.0+, monitor:
- Memory usage over time
- Connection pool statistics
- Fiber/thread count

### ⚠️ Gem Updates

When updating Solid Queue or Solid Cache:
1. **Review release notes** for internal API changes
2. **Test patches still apply** correctly
3. **Re-run tests** to ensure compatibility
4. **Monitor logs** for warnings about overridden methods

## Monitoring

### Check Connection Pool Health

```ruby
# In rails console
SolidQueue::Record.connection_pool.stat
# => {:size=>15, :connections=>8, :busy=>2, :dead=>0, :idle=>6, :waiting=>0, :checkout_timeout=>5}

SolidCache::Record.connection_pool.stat
# => {:size=>10, :connections=>5, :busy=>1, :dead=>0, :idle=>4, :waiting=>0, :checkout_timeout=>5}
```

**Watch for:**
- `waiting > 0` - Threads waiting for connections (increase pool size)
- `busy == size` - Pool at capacity
- `dead > 0` - Dead connections (investigate database issues)

### Check Isolation Level

```ruby
ActiveSupport::IsolatedExecutionState.isolation_level
# => :fiber
```

### Monitor Logs

Look for these indicators of problems:
```
ActiveRecord::ConnectionTimeoutError: could not obtain a database connection
# → Pool size too small

Unexpected error: connection not checked out
# → Connection leasing problem in patches

Memory bloat in production
# → Possible fiber/connection leak
```

## Testing the Patches

### Basic Functionality Test

```ruby
# Test Solid Cache with fiber isolation
Rails.cache.write("test_key", "test_value")
Rails.cache.read("test_key")
# => "test_value"

# Test Solid Queue with fiber isolation
TestJob.perform_later("test_arg")
# Check logs for successful job execution
```

### Load Test (Development)

```ruby
# Spawn concurrent cache operations
100.times.map do |i|
  Thread.new do
    Rails.cache.write("key_#{i}", "value_#{i}")
    Rails.cache.read("key_#{i}")
  end
end.each(&:join)

# Spawn concurrent jobs
100.times { TestJob.perform_later("test") }

# Monitor connection pools (should not exhaust)
```

### Stress Test (Staging)

Run under load and monitor:
- Memory usage (should be stable)
- Connection pool stats (should not max out)
- Job success rate (should be 100%)
- Cache hit rate (should be normal)

## Rollback Plan

If issues occur, you can quickly rollback:

### Option 1: Disable permanent_connection_checkout (Safest for Connection Intercept)

```ruby
# config/application.rb
# Comment out or remove this line:
# config.active_record.permanent_connection_checkout = :disallowed

# Keep fiber isolation if desired:
config.active_support.isolation_level = :fiber  # This is stable with fiber-safe patches
```

This will:
- Disable the connection intercept patch (it checks for `:disallowed`)
- Keep fiber-safe patches active (they're more battle-tested)
- Allow Solid Queue to use `.connection` normally

### Option 2: Disable Fiber Isolation

```ruby
# config/application.rb
config.active_support.isolation_level = :thread  # Change from :fiber
# config.active_record.permanent_connection_checkout = :disallowed  # Can stay commented
```

This will disable ALL patches (they check for `:fiber` or `:disallowed`).

### Option 3: Remove Connection Intercept Patch Only

```bash
rm config/initializers/solid_queue_connection_intercept.rb
# Keep fiber-safe patches:
# - solid_cache_fiber_safe.rb (still works)
# - solid_queue_fiber_safe.rb (still works)
```

Then comment out the `:disallowed` setting and restart.

### Option 4: Remove All Patches

```bash
rm config/initializers/solid_cache_fiber_safe.rb
rm config/initializers/solid_queue_connection_intercept.rb
rm config/initializers/solid_queue_fiber_safe.rb
git checkout config/database.yml  # Restore original pool sizes
```

Then restart the application.

## Alternative: Don't Use Fiber Isolation

**Unless you're using a fiber-based web server (Falcon, async-http), use thread isolation:**

```ruby
# config/application.rb
config.active_support.isolation_level = :thread  # Simpler and proven
```

**Benefits of thread isolation:**
- ✅ Proven stable with Solid Queue/Cache
- ✅ No custom patches needed
- ✅ Lower connection pool requirements
- ✅ Simpler debugging

**When to use fiber isolation:**
- You're running Falcon or another fiber-based server
- You have custom fiber-based concurrency
- You've tested thoroughly and understand the trade-offs

## Resources

- [Rails Threading and Code Execution Guide](https://guides.rubyonrails.org/threading_and_code_execution.html)
- [Rails Fiber-Safe Connection Pools](https://blog.saeloun.com/2022/02/23/rails-fiber-safe-connection-pools/)
- [Solid Queue Connection Pool Sizing](https://github.com/rails/solid_queue/issues/271)
- [Rails Issue #52617: Memory leak with fiber isolation](https://github.com/rails/rails/issues/52617)
- [Rails PR #51349: permanent_connection_checkout](https://github.com/rails/rails/pull/51349)

## Support

If you encounter issues with these patches:
1. Check logs for specific error messages
2. Verify connection pool stats
3. Try disabling fiber isolation as a test
4. Consider filing an issue with Solid Queue/Cache maintainers about official fiber support

---

**Last Updated:** 2025-09-30
**Rails Version:** 8.0.2.1
**Solid Queue Version:** Check Gemfile.lock
**Solid Cache Version:** Check Gemfile.lock