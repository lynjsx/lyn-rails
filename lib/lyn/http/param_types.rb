# frozen_string_literal: true

module Lyn
  module Http
    # Typed route, query and form parameters. A parameter's type comes from its default value:
    #
    #   route "/users/:id"
    #   def Show(id: Integer, tab: "profile", page: 1)   # id: an integer, required; page: an integer, from ?page=
    #
    # Integer, Float and String as the default mark a required parameter of that type; 0, 1.5, true/false mark an
    # optional one. A value that isn't of the type makes a page route not match (404) and an endpoint answer 400.
    module ParamTypes
      MARKERS = { "Integer" => :int, "Float" => :float, "String" => :string }.freeze
      INVALID = Object.new.freeze
      MAX_DIGITS = 40 # no number is longer, and converting one takes time quadratic in its length
      NAMES = { int: "an integer", float: "a number", bool: "true or false", string: "text" }.freeze

      module_function

      def type_of(default_code)
        dc = default_code.to_s.strip
        return MARKERS[dc] if MARKERS.key?(dc)
        return :bool if %w[true false].include?(dc)
        return :int if dc.match?(/\A-?\d+\z/)
        return :float if dc.match?(/\A-?\d+\.\d+\z/)
        nil
      end

      # Integer / Float / String as the default: the parameter must be given
      def required_marker?(default_code)
        MARKERS.key?(default_code.to_s.strip)
      end

      # The value converted to the type, or INVALID. Values that aren't strings (from a JSON body) are checked.
      def coerce(val, type)
        return val if type.nil? || val.nil?
        case type
        when :string
          val.is_a?(String) ? val : INVALID
        when :int
          return val if val.is_a?(Integer)
          s = val.is_a?(String) ? val.strip : nil
          s && s.bytesize <= MAX_DIGITS && s.match?(/\A-?\d+\z/) ? s.to_i : INVALID
        when :float
          return val.to_f if val.is_a?(Numeric)
          s = val.is_a?(String) ? val.strip : nil
          s && s.bytesize <= MAX_DIGITS && s.match?(/\A-?\d+(?:\.\d+)?(?:[eE][-+]?\d{1,3})?\z/) ? s.to_f : INVALID
        when :bool
          return val if val == true || val == false
          low = val.to_s.strip.downcase
          return true if %w[true 1 yes on].include?(low)
          return false if %w[false 0 no off].include?(low) || low.empty?
          INVALID
        else
          val
        end
      end

      def describe(type)
        NAMES[type] || type.to_s
      end
    end
  end
end
