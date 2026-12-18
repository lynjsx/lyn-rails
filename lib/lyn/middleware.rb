# frozen_string_literal: true

module Lyn
  # Named middleware for pages, layouts, endpoints and server functions, and for the whole app from lyn.json.
  #
  #   # bootstrap.rb
  #   Lyn::Middleware.define(:verified) do |req, next_fn|
  #     req.user && req.user["verified"] ? next_fn.call(req) : Lyn::Http::Response.redirect("/verify")
  #   end
  #
  #   # a .lynr file
  #   middleware :verified
  #   def Billing ... end
  #
  # A middleware is anything with call(req, next_fn): a block, a lambda, or a class (its .call or .new.call).
  # It returns next_fn.call(req) (what the page, endpoint or function gives) or its own answer: a Response,
  # or a raised Lyn::RpcError. For a server function called from the browser, a Response it returns refuses the
  # call with that status.
  module Middleware
    class << self
      def define(name, callable = nil, &block)
        registry[name.to_s] = callable || block || raise(ArgumentError, "middleware #{name} needs a block or a callable")
      end

      def registry
        @registry ||= {}
      end

      def reset!
        @registry = {}
      end

      # The callable a name stands for: a defined name, else a class or module of that name
      def resolve(name)
        key = name.to_s
        return registry[key] if registry.key?(key)
        const = Object.const_get(key.delete_prefix("::"))
        return const if const.respond_to?(:call)
        return const.new if const.is_a?(Class) && const.method_defined?(:call)
        raise Lyn::Error, "middleware #{key} has no call(req, next_fn)"
      rescue NameError => e
        raise if e.is_a?(NoMethodError)
        raise Lyn::Error, "Unknown middleware #{key}: define it with Lyn::Middleware.define(:#{key}) { |req, next_fn| ... }"
      end

      # Runs the named middleware around the block (the first name outermost)
      def run(names, req, &final)
        list = Array(names)
        return final.call(req) if list.empty?
        chain = final
        list.reverse_each do |n|
          mw = resolve(n)
          inner = chain
          chain = ->(r) { mw.call(r, inner) }
        end
        chain.call(req)
      end
    end
  end
end
