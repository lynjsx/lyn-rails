# frozen_string_literal: true

require "uri"
require_relative "../env"

module Lyn
  class Studio
    SECRET_ENV_RE = /SECRET|TOKEN|PASS|PWD|KEY|CREDENTIAL|AUTH|PRIVATE|SALT|PEM|CERT|DSN|DATABASE_URL/i

    # Texts of any origin, made fit for a JSON answer: valid UTF-8, and cut without half a character at the end.
    module Text
      module_function

      # text with the replacement character for each byte that isn't UTF-8
      def utf8(text)
        text = text.to_s
        return text if text.encoding == Encoding::UTF_8 && text.valid_encoding?
        text = text.encoding == Encoding::UTF_8 || !text.valid_encoding? || text.encoding == Encoding::BINARY ? text.dup.force_encoding(Encoding::UTF_8) : text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
        text.scrub
      end

      # [the start of a text, whether something of it is missing]: at most `bytes` of it as valid UTF-8, then … when
      # there was more. The rest is never looked at: a mail of many megabytes costs no more than what is kept of it.
      def start(text, bytes)
        text = text.to_s
        head = utf8(text.byteslice(0, bytes + 4)) # (4: a character that is cut there is behind the limit)
        [cut_bytes(head, bytes), text.bytesize > bytes || head.bytesize > bytes]
      end

      # At most `characters` of a UTF-8 text, then … when there was more
      def cut(text, characters)
        text.length > characters ? "#{text[0, characters]}…" : text
      end

      # At most `bytes` of a UTF-8 text, then … when there was more
      def cut_bytes(text, bytes)
        return text if text.bytesize <= bytes
        bytes -= 1 while bytes.positive? && (text.getbyte(bytes) & 0xC0) == 0x80 # (in the middle of a character)
        "#{text.byteslice(0, bytes)}…"
      end

      # The name of an object's class without its module; "custom" when the class has none, or is Object
      def name_of(object)
        name = object.class.name.to_s.split("::").last
        name.nil? || name == "Object" ? "custom" : name
      end
    end

    # The one place that takes secrets out of messages before Lyn Studio shows or keeps them: a driver's message can
    # repeat the address it was given, password included.
    module Mask
      TEXT = "••••••••"
      CHARACTERS = 1000
      # More of a message than this isn't even looked at
      BYTES = 64 * 1024

      # Columns that hold secrets, by the words of their names (a carbon_footprint holds no otp)
      SECRET_COLUMN_RE = /passw|passcode|passphrase|secret|token|salt|digest|credential|(?:api|private|access|encryption|signing)_?key|(?:recovery|backup)_?code|(?:\A|_)(?:pwd|pw|pass|[th]?otp|pin|cvv|cvc)(?:_|\z)/

      module_function

      def secret_column?(name)
        SECRET_COLUMN_RE.match?(Text.utf8(name).gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase)
      end

      # What secrets leaves of a message, at most 1,000 characters of it
      def message(message)
        Text.cut(secrets(Text.start(message, BYTES)[0]), CHARACTERS)
      end

      # The message without the user and password of an address (also one that can't be parsed, or without a scheme), the
      # values of password= and the like, and the values of secret settings
      def secrets(message)
        message = Text.utf8(message)
        known = settings
        message = message.gsub(Regexp.union(known)) { TEXT } unless known.empty?
        message = message.gsub(/\S+/) { |word| address(word) }
        message.gsub(/\b(password|passwd|pwd)(\s*=\s*)(?:"[^"]*"?|'[^']*'?|[^\s;,&)]+)/i) { "#{$1}#{$2}#{TEXT}" }
      end

      # A word without what an address in it has before its last @ (S3cr/et@1 is a password somebody has):
      # redis://app:secret@host, and app:secret@host as many clients are given it. ann@x.example has no password and stays.
      def address(word)
        at = word.rindex("@") or return word
        before = word[0, at]
        scheme = before.index("://")
        return "#{before[0, scheme + 3]}#{TEXT}#{word[at..]}" if scheme
        # The first colon with something behind it; not one after a closing quote, as in {"id":7,"to":"ann@x.example"}
        colon = -1
        loop do
          colon = before.index(":", colon + 1) or return word
          break if colon < at - 1 && !quote_ends?(before[[0, colon - 8].max...colon])
        end
        user = before[0, colon].rindex(/["'`(<\[{=,;]/)
        "#{before[0, user ? user + 1 : 0]}#{TEXT}#{word[at..]}"
      end

      # Whether text ends with a quote that closes: one at the start, or after a sign (dsn=':secret@host'), opens
      def quote_ends?(text)
        name = text.sub(/["'\\]+\z/, "") # (also \", in JSON that is a text of other JSON)
        text.end_with?('"', "'") && !name.empty? && !"(<[{=,;:`".include?(name[-1])
      end

      # The value of a request's or response's header, or TEXT for one that carries a secret
      def header(name, value)
        name = name.to_s.tr("-", "_")
        %w[cookie set_cookie].include?(name.downcase) || SECRET_ENV_RE.match?(name) ? TEXT : secrets(url(value.to_s))
      end

      # An address without the values of secret names in its query (/reset?token=), also in an address in it
      # (/login?next=/reset?token=)
      def url(address)
        Text.utf8(address).gsub(/([?&;])([^=&;?#\s]+)=([^&;#\s]+)/) do |pair|
          before, name, value = $1, $2, $3
          SECRET_ENV_RE.match?(decoded(name)) || holds_secret?(value) ? "#{before}#{name}=#{TEXT}" : pair
        end
      end

      # Whether a value of a query is an address with a secret in its own query, however often it is encoded. The block says
      # which names are secret
      def holds_secret?(value, &secret)
        secret ||= ->(name) { SECRET_ENV_RE.match?(name) }
        value = Text.utf8(value)
        4.times do
          return true if value.scan(/[?&;]([^=&;?#\s]+)=[^&;#\s]/).any? { |(name)| secret.call(decoded(name)) }
          plain = decoded(value)
          return false if plain == value
          value = plain
        end
        true # (encoded more often than any program does: what it says isn't known)
      end

      def decoded(text)
        text.include?("%") ? Text.utf8(text.b.gsub(/%([0-9a-fA-F]{2})/n) { $1.hex.chr }) : text
      end

      # Of the shell and the system, and no secrets, though their names look like it: every message with the path of the
      # app's folder would lose it
      NO_SECRETS = %w[PWD OLDPWD SSH_AUTH_SOCK XAUTHORITY].freeze

      # The values of the settings whose names say that they are secret, from .env files and the environment, as they
      # are and as an address has them; the longest first. (Not one of less than 4 characters: it is in every text. Not a
      # folder either, such as AUTH_HOME: the app's own is in the message of each error in its files.)
      def settings
        pairs = Lyn::Env.loaded_keys.map { |key| [key, Lyn::Env.loaded(key)] } + ENV.to_a.reject { |key, _| NO_SECRETS.include?(key) }
        values = pairs.filter_map { |key, value| Text.utf8(value) if value.to_s.length >= 4 && SECRET_ENV_RE.match?(key) && !folder?(value) }.uniq
        values.flat_map { |value| [value, URI.encode_uri_component(value)] }.uniq.sort_by { |value| -value.length }
      end

      def folder?(value)
        value.start_with?("/") && !value.include?("\0") && File.directory?(value)
      end
    end
  end
end
