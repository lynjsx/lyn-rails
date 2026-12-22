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

      module_function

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
        # The first colon with something behind it; not those of {"id":7,"to":"ann@x.example"}
        colon = before.index(/(?<!"):(?=.)/m) or return word
        user = before[0, colon].rindex(/["'`(<\[{=,;]/)
        "#{before[0, user ? user + 1 : 0]}#{TEXT}#{word[at..]}"
      end

      # Of the shell and the system, and no secrets, though their names look like it: every message with the path of the
      # app's folder would lose it
      NO_SECRETS = %w[PWD OLDPWD SSH_AUTH_SOCK XAUTHORITY].freeze

      # The values of the settings whose names say that they are secret, from .env files and the environment, as they
      # are and as an address has them; the longest first. (Not one of less than 4 characters: it is in every text.)
      def settings
        pairs = Lyn::Env.loaded_keys.map { |key| [key, Lyn::Env.loaded(key)] } + ENV.to_a.reject { |key, _| NO_SECRETS.include?(key) }
        values = pairs.filter_map { |key, value| Text.utf8(value) if value.to_s.length >= 4 && SECRET_ENV_RE.match?(key) }.uniq
        values.flat_map { |value| [value, URI.encode_uri_component(value)] }.uniq.sort_by { |value| -value.length }
      end
    end
  end
end
