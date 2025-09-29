# Fiber Patch for Solid Queue Cache

An experimental patch repository testing Rails 8 fiber-level isolation with Solid Queue.

## What is this?

This repository stores temporary output from an experiment with Rails 8's fiber-level isolation features. The experiment explores the interaction between:

- `config.active_support.isolation_level = :fiber`
- `config.active_record.permanent_connection_checkout = :disallowed`

## Configuration

The following settings were applied in the Rails application:

```ruby
config.active_support.isolation_level = :fiber

# Permanent connection checkout cannot be :disallowed with the current patches
# because executor.wrap relies on automatic connection management
config.active_record.permanent_connection_checkout = :disallowed
```

## Note

This is a **temporary/experimental** repository for testing purposes. The patches and configurations here are for exploration and may not represent production-ready code.