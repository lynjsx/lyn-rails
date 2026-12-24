# frozen_string_literal: true

require "json"

# The answers of the Studio and the Admin Console as studio_api_shapes.txt writes them, and what is different between
# one and an answer: names and types.
module ApiShapes
  FILE = File.expand_path("studio_api_shapes.txt", __dir__)
  TYPES = %w[string number bool null any true].freeze

  Error = Class.new(StandardError)

  # { "overview" => shape, ... }
  def self.all
    @all ||= read(File.read(FILE, encoding: "UTF-8").gsub(/^#.*\n/, ""))
  end

  def self.read(text)
    text.split(%r{^(?=[a-z][\w/-]* = )}).reject { |entry| entry.strip.empty? }.each_with_object({}) do |entry, shapes|
      action, shape = entry.split(" = ", 2)
      raise Error, "#{action} is there twice" if shapes.key?(action)
      shapes[action] = parse(shape)
    end
  end

  # A shape is an array of alternatives: a type's name, { list: shape } or { fields: { "name" => shape } }
  def self.parse(text)
    tokens = text.scan(/"[^"]*"|<\w+>|\w+\??|\S/)
    shape = alternatives(tokens)
    raise Error, "Left over: #{tokens.first(8).join(' ')}" if tokens.any?
    shape
  end

  def self.alternatives(tokens)
    found = []
    loop do
      token = tokens.shift
      case token
      when "[" then found << { list: alternatives(tokens) } and expect("]", tokens)
      when "{" then found << { fields: fields(tokens) }
      when /\A"/, *TYPES then found << token
      else raise Error, "Not a type: #{token || 'the end'}"
      end
      break unless tokens.first == "|"
      tokens.shift
    end
    found
  end

  def self.fields(tokens)
    out = {}
    until tokens.first == "}"
      name = tokens.shift
      raise Error, "Not a field's name, or one that is there twice: #{name}" if !name.to_s.match?(/\A(?:<\w+>|\w+\??)\z/) || out.key?(name)
      expect(":", tokens)
      out[name] = alternatives(tokens)
      expect(",", tokens) unless tokens.first == "}"
    end
    tokens.shift
    out
  end

  def self.expect(token, tokens)
    raise Error, "Expected #{token} before: #{tokens.first(8).join(' ')}" unless tokens.first == token
    tokens.shift
  end

  # What is different (nil: nothing). seen gets the fields that the answer had, by their path
  def self.problem(shape, value, path, seen = {})
    problems = shape.map do |one|
      here = {}
      found = problem_with(one, value, path, here)
      return seen.merge!(here) && nil if found.nil?
      found
    end
    problems.max_by { |p| p[/\A\S+/].length } # (the one about a field inside, rather than "isn't null")
  end

  def self.problem_with(shape, value, path, seen)
    is = "#{path} is #{JSON.generate(value)[0, 80]}"
    if shape.is_a?(String)
      fits = case shape
             when "string" then value.is_a?(String)
             when "number" then value.is_a?(Numeric)
             when "bool" then [true, false].include?(value)
             when "null" then value.nil?
             when "true" then value == true
             when "any" then true
             else value == shape[1...-1]
             end
      return fits ? nil : "#{is}, not #{shape}"
    end
    if shape[:list]
      return "#{is}, not a list" unless value.is_a?(Array)
      value.each_with_index { |item, i| (found = problem(shape[:list], item, "#{path}[#{i}]", seen)) && (return found) }
      return nil
    end
    return "#{is}, not an object" unless value.is_a?(Hash)
    other = shape[:fields].find { |name, _| name.start_with?("<") }&.last
    known = shape[:fields].reject { |name, _| name.start_with?("<") }
    known.each do |name, types|
      plain = name.delete_suffix("?")
      unless value.key?(plain)
        return "#{path}.#{plain} is documented but isn't there" if plain == name
        next
      end
      seen["#{path}.#{plain}".gsub(/\[\d+\]/, "[]")] = true
      (found = problem(types, value[plain], "#{path}.#{plain}", seen)) && (return found)
    end
    value.each do |name, item|
      next if known.key?(name) || known.key?("#{name}?")
      return "#{path}.#{name} isn't in the document" if other.nil?
      (found = problem(other, item, "#{path}.#{name}", seen)) && (return found)
    end
    nil
  end

  # Every field a shape has, by its path
  def self.paths(shape, path)
    shape.flat_map do |one|
      next [] if one.is_a?(String)
      next paths(one[:list], "#{path}[]") if one[:list]
      one[:fields].reject { |name, _| name.start_with?("<") }.flat_map do |name, types|
        plain = "#{path}.#{name.delete_suffix('?')}"
        [plain, *paths(types, plain)]
      end
    end
  end
end
