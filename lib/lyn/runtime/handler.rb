# frozen_string_literal: true

module Lyn
  module Runtime
    class Handler
      NOOP = new.freeze

      def call(*_args)
        nil
      end
    end
  end
end
