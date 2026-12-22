# frozen_string_literal: true

require_relative "../errors"

module Lyn
  module Http
    # The JSON object a call to Studio's or the Admin Console's API sends, read by field: a field of the wrong type is a
    # 422 that names it, never Ruby's conversion of it (["a"].to_s is '["a"]', 1.9.to_i is 1). (lyn-php: JsonBody)
    class JsonBody
      # The request's body; an empty one has no fields (a 400 with required: true). Invalid JSON, a list or a plain
      # value: 400.
      def self.of(request, required: false)
        data = request.json
        raise RpcError.new("Send a JSON object", 400) unless data.is_a?(Hash) || (data.nil? && !required && request.raw_body.b.strip.empty?)
        new(data || {})
      end

      def initialize(fields)
        @fields = fields
      end

      def key?(name)
        !@fields[name].nil?
      end

      def [](name)
        @fields[name]
      end

      # Text (or a number, as text), without spaces around it; "" when it is missing or null
      def text(name)
        value = @fields[name]
        return value.strip if value.is_a?(String)
        return value.to_s if value.nil? || value.is_a?(Integer) || value.is_a?(Float)
        raise RpcError.new("\"#{name}\" must be text", 422)
      end

      # An id as it was sent, a number or text: "7" and 7 can be different ids. nil when it is missing, null or "".
      def id(name = "id")
        value = @fields[name]
        return value if value.nil? || value.is_a?(Integer)
        raise RpcError.new("\"#{name}\" must be an id: a whole number or text", 422) unless value.is_a?(String)
        value.strip.empty? ? nil : value.strip
      end

      # The id of a row whose ids count up from 1. nil when it is missing, null, "" or 0.
      def row_id(name = "id")
        value = id(name)
        return nil if value.nil? || value == 0
        return value.to_i if value.to_s.match?(/\A[1-9]\d{0,17}\z/)
        raise RpcError.new("\"#{name}\" must be a whole number, 1 or more", 422)
      end

      def number(name, default, range)
        value = @fields[name]
        return default if value.nil?
        raise RpcError.new("\"#{name}\" must be a whole number", 422) unless value.is_a?(Integer) || (value.is_a?(String) && value.match?(/\A-?\d{1,18}\z/))
        value.to_i.clamp(range)
      end

      # True only for true (also 1 and "1"): a field that switches something on must not do so by its type
      def flag(name)
        value = @fields[name]
        return true if [true, 1, "1"].include?(value)
        return false if [nil, false, 0, "0", ""].include?(value)
        raise RpcError.new("\"#{name}\" must be true or false", 422)
      end

      # A list of texts and whole numbers, as text; [] when it is missing or null
      def texts(name)
        list = @fields[name]
        return [] if list.nil?
        raise RpcError.new("\"#{name}\" must be a list", 422) unless list.is_a?(Array)
        list.map do |value|
          raise RpcError.new("\"#{name}\" must hold only texts and whole numbers", 422) unless value.is_a?(String) || value.is_a?(Integer)
          value.to_s
        end
      end

      # A list of row ids (see row_id)
      def row_ids(name)
        texts(name).map { |value| JsonBody.new({ name => value }).row_id(name) || raise(RpcError.new("\"#{name}\" must hold ids", 422)) }
      end
    end
  end
end
