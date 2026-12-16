# frozen_string_literal: true

module Lyn
  module Runtime
    # Shared state across islands via `context(:key, default)` with server_only / allow / guard policies.
    class ContextStore
      Policy = Struct.new(:server_only, :allow, :guard, :default, keyword_init: true)

      class << self
        def policies
          @policies ||= {}
        end

        def values
          Thread.current[:lyn_context] ||= {}
        end

        def reset!
          Thread.current[:lyn_context] = {}
        end

        def reset_policies!
          @policies = {}
        end

        def define(key, default: nil, server_only: false, allow: nil, guard: nil)
          policies[key.to_s] = Policy.new(
            server_only: server_only,
            allow: allow,
            guard: guard,
            default: default
          )
        end

        def set(key, value)
          values[key.to_s] = value
        end

        def read(key, fallback = nil)
          k = key.to_s
          return values[k] if values.key?(k)
          pol = policies[k]
          return pol.default unless pol.nil? || pol.default.nil?
          fallback
        end

        # Whether a context value may be sent to the browser: not when server_only, and only to a user the guard
        # (a callable) and allow (abilities as for `auth`, or a callable) let through
        def exposed?(key, user: nil)
          pol = policies[key.to_s]
          return true unless pol
          return false if pol.server_only
          return false if pol.guard && !pol.guard.call(user)
          if pol.allow
            return !!pol.allow.call(user) if pol.allow.respond_to?(:call)
            return Array(pol.allow).any? { |ability| ::Lyn::Auth.allowed?(user, ability.to_s) }
          end
          true
        rescue StandardError
          false
        end

        # The value an island's state may carry to the browser: value itself, or nil when the policy keeps it on
        # the server for this user (compiled components call this for every context(...) they read)
        def client_value(key, value, user: ::Lyn::Auth.current_user)
          exposed?(key, user: user) ? value : nil
        end
      end
    end
  end
end
