# frozen_string_literal: true

module Lyn
  class Error < StandardError; end

  # lyn.json can't be used as it is (not JSON, or a key an app must not start without)
  class ConfigError < Error; end

  class CompileError < Error
    attr_reader :file, :line, :col, :raw_message

    def initialize(message, file: "<eval>", line: 1, col: 1)
      @file = file
      @line = line
      @col = col
      @raw_message = message
      super("#{file}:#{line}:#{col}: #{message}")
    end
  end

  class RpcError < Error
    attr_reader :status, :data

    def initialize(message, status = 400, data: nil)
      @status = status
      @data = data
      super(message)
    end
  end

  class ValidationError < RpcError
    attr_reader :errors

    def initialize(errors, message: "Validation failed")
      @errors = errors
      super(message, 422, data: { "errors" => errors })
    end
  end

  class AuthError < RpcError
    def initialize(message = "Authentication required", status = 401)
      super(message, status)
    end
  end

  class RateLimitError < RpcError
    def initialize(message = "Too many requests", retry_after: 60)
      super(message, 429, data: { "retry_after" => retry_after })
    end
  end
end
