# frozen_string_literal: true

module Lyn
  # Lightweight synchronous Domain Event Bus connecting business events to LiveHub, Mail, and Queue.
  module Events
    class << self
      def listeners
        @listeners ||= Hash.new { |h, k| h[k] = [] }
      end

      def on(event_name, &block)
        listeners[event_name.to_s] << { block: block, once: false }
      end

      def once(event_name, &block)
        listeners[event_name.to_s] << { block: block, once: true }
      end

      def emit(event_name, payload = {})
        list = listeners[event_name.to_s].dup
        listeners[event_name.to_s].reject! { |entry| entry[:once] }
        list.map { |entry| entry[:block].call(payload) }
      end

      def clear!
        @listeners = Hash.new { |h, k| h[k] = [] }
      end
      alias reset! clear!
    end
  end
end
