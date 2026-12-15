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

        def exposed?(key, user: nil)
          pol = policies[key.to_s]
          return true unless pol
          return false if pol.server_only
          return !!pol.guard.call(user) if pol.guard
          true
        end
      end
    end
  end
end
