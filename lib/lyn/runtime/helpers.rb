# frozen_string_literal: true

require_relative "raw_html"
require_relative "page"
require_relative "z_index"
require_relative "context_store"
require_relative "live_hub"
require_relative "../errors"

module Lyn
  module Runtime
    # Mixed into every compiled .lynr module (`extend ::Lyn::Runtime::Helpers`) so components and
    # server functions can call idiomatic Lyn helpers directly.
    module Helpers
      Page = ::Lyn::Runtime::Page
      Env = ::Lyn::Env
      Db = ::Lyn::Db
      Cache = ::Lyn::Cache
      Queue = ::Lyn::Queue
      Schedule = ::Lyn::Schedule
      Storage = ::Lyn::Storage
      Mail = ::Lyn::Mail
      Auth = ::Lyn::Auth
      Permissions = ::Lyn::Permissions
      Admin = ::Lyn::Admin
      Events = ::Lyn::Events
      Service = ::Lyn::Service

      def is_allowed(permission, user = :__current__)
        ::Lyn::Permissions.allowed?(permission, user)
      end

      def isAllowed(permission, user = :__current__)
        ::Lyn::Permissions.allowed?(permission, user)
      end

      def env(key, default = nil)
        ::Lyn::Env.get(key, default)
      end

      def dispatch_job(name, payload = {}, **opts)
        ::Lyn::Queue.dispatch(name, payload, **opts)
      end

      def job_progress(id)
        ::Lyn::Queue.progress(id)
      end

      def emit_event(name, payload = {})
        ::Lyn::Events.emit(name, payload)
      end

      def raw_html(str)
        RawHtml.new(str.to_s)
      end

      def z_index(layer = :base, offset = 0)
        ZIndex.get(layer, offset)
      end

      def z_index_next(layer = :modal)
        ZIndex.next(layer)
      end

      def z_index_release(layer, value)
        ZIndex.release(layer, value)
      end

      def live_notify(channel, payload = nil)
        LiveHub.notify(channel, payload)
      end

      def navigate(_url, **_opts)
        nil
      end

      # Longer digit strings aren't numbers to validate: converting one takes time quadratic in its length
      MAX_DIGITS = 400

      EMPTY_IS_NIL = %w[integer int numeric boolean in].freeze

      # Lightweight built-in validator matching Lyn's `validate(data, rules)` returning validated keys
      # or raising Lyn::ValidationError (HTTP 422).
      def validate(data, rules)
        input = data.is_a?(Hash) ? data.transform_keys(&:to_s) : {}
        clean = {}
        errors = {}

        rules.each do |field, rule_str|
          key = field.to_s
          val = input[key]
          parts = rule_str.is_a?(Array) ? rule_str : rule_str.to_s.split("|")
          field_errs = []
          # A form sends an empty field as "": for a number, a date or a choice that may be left out, that is "nothing"
          if val.is_a?(String) && val.strip.empty? && parts.include?("nullable") && parts.any? { |r| EMPTY_IS_NIL.include?(r.to_s.split(":", 2).first) }
            clean[key] = nil
            next
          end

          numeric = val.is_a?(Numeric) ||
                    parts.any? { |r| %w[integer int numeric].include?(r.to_s.split(":", 2).first) }
          parts.each do |rule|
            name, arg = rule.to_s.split(":", 2)
            case name
            when "required"
              field_errs << "is required" if val.nil? || (val.is_a?(String) && val.strip.empty?) || (val.is_a?(Array) && val.empty?)
            when "string"
              field_errs << "must be a string" unless val.nil? || val.is_a?(String)
            when "integer", "int"
              unless val.nil? || val.is_a?(Integer) || (val.is_a?(String) && val.match?(/\A-?\d{1,#{MAX_DIGITS}}\z/))
                field_errs << "must be an integer"
              end
            when "numeric"
              unless val.nil? || val.is_a?(Numeric) || (val.is_a?(String) && val.length <= MAX_DIGITS && val.match?(/\A-?\d+(?:\.\d+)?\z/))
                field_errs << "must be a number"
              end
            when "email"
              if val && !val.to_s.empty? && !val.to_s.match?(/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/)
                field_errs << "must be a valid email"
              end
            when "min", "max"
              lim = Integer(arg.to_s, 10, exception: false) || Float(arg.to_s, exception: false)
              raise ArgumentError, "validate rule #{rule.inspect} needs a number" if lim.nil?
              lim = lim.to_i if lim == lim.floor
              # With integer/numeric among the rules (or a number given), "17" is the number 17, not two characters
              num = numeric ? numeric_value(val) : nil
              size = if num then num
                     elsif val.is_a?(String) then val.length
                     elsif val.is_a?(Array) then val.length
                     end
              unit = num || val.is_a?(Numeric) ? "" : (val.is_a?(Array) ? " items" : " characters")
              if size && name == "min" && size < lim
                field_errs << "must be at least #{lim}#{unit}"
              elsif size && name == "max" && size > lim
                field_errs << "must be at most #{lim}#{unit}"
              end
            when "in"
              allowed = arg.to_s.split(",")
              field_errs << "must be one of: #{allowed.join(', ')}" if val && !allowed.include?(val.to_s)
            when "nullable", "sometimes", "boolean", "array"
              case name
              when "boolean"
                field_errs << "must be true or false" unless val.nil? || [true, false, 0, 1, "0", "1", "true", "false"].include?(val)
              when "array"
                field_errs << "must be a list" unless val.nil? || val.is_a?(Array)
              end
            else
              # A misspelt rule ("requird", "mni:3") would otherwise check nothing
              raise ArgumentError, "Unknown validate rule #{name.inspect}"
            end
          end

          if field_errs.empty?
            clean[key] = val if input.key?(key)
          else
            errors[key] = field_errs
          end
        end

        raise ValidationError.new(errors) unless errors.empty?
        clean
      end

      def numeric_value(val)
        return val if val.is_a?(Numeric)
        return nil unless val.is_a?(String) && val.length <= MAX_DIGITS && val.strip.match?(/\A-?\d+(?:\.\d+)?\z/)
        val.include?(".") ? val.to_f : val.to_i
      end
      private :numeric_value
    end
  end
end
