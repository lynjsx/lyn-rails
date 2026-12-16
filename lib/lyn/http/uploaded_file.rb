# frozen_string_literal: true

require "fileutils"
require "securerandom"
require_relative "../errors"

module Lyn
  module Http
    # Represents a file uploaded via multipart/form-data (zero external dependencies).
    class UploadedFile
      attr_reader :field_name, :filename, :content_type, :bytes

      # Leading bytes of types whose content can be checked: a client's Content-Type is only a claim
      SIGNATURES = {
        "image/png" => ["\x89PNG\r\n\x1A\n".b],
        "image/jpeg" => ["\xFF\xD8\xFF".b],
        "image/gif" => ["GIF87a".b, "GIF89a".b],
        "application/pdf" => ["%PDF-".b]
      }.freeze

      # A filename as the client sent it, reduced to its last path part (either separator: a Windows browser
      # may send C:\\Users\\x\\..\\evil.php), without control characters
      def self.clean_filename(name)
        base = name.to_s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
                   .split(%r{[/\\]}).last.to_s
                   .gsub(/[\x00-\x1F\x7F]/, "")
                   .strip
                   .sub(/\A\.+/, "") # no hidden files (.htaccess, .env) and no "." or ".."
        base.empty? ? "upload" : base
      end

      def initialize(field_name:, filename:, content_type:, bytes:)
        @field_name = field_name.to_s
        @filename = self.class.clean_filename(filename)
        @content_type = (content_type || "application/octet-stream").to_s
        @bytes = bytes.to_s.b
      end

      def size
        @bytes.bytesize
      end

      def read
        @bytes
      end

      # The extension of the client's file name: a claim, like the Content-Type. Store under safe_extension.
      def extension
        File.extname(@filename).delete_prefix(".").downcase
      end

      EXTENSIONS = { "image/png" => "png", "image/jpeg" => "jpg", "image/gif" => "gif", "image/webp" => "webp",
                     "application/pdf" => "pdf" }.freeze

      # The type the bytes say they are (PNG, JPEG, GIF, WebP, PDF), whatever the client claimed; nil otherwise
      def detected_type
        return "image/webp" if @bytes.start_with?("RIFF".b) && @bytes.byteslice(8, 4) == "WEBP".b
        SIGNATURES.each { |type, sigs| return type if sigs.any? { |sig| @bytes.start_with?(sig) } }
        nil
      end

      # An extension to store the file under, from its content: "png" for PNG bytes named evil.php, "bin" for
      # bytes of no known type. Never the client's file name, which could say .php, .html or .svg.
      def safe_extension
        EXTENSIONS.fetch(detected_type, "bin")
      end

      def validate!(max_bytes: nil, mimes: nil, extensions: nil)
        if max_bytes && size > max_bytes
          raise ValidationError.new({ @field_name => ["exceeds maximum size of #{max_bytes} bytes"] })
        end
        if mimes && !Array(mimes).empty? && !Array(mimes).include?(@content_type)
          raise ValidationError.new({ @field_name => ["unsupported content type #{@content_type}"] })
        end
        if mimes && !Array(mimes).empty? && !content_matches_type?
          raise ValidationError.new({ @field_name => ["content is not #{@content_type}"] })
        end
        if extensions && !Array(extensions).empty? && !Array(extensions).map(&:downcase).include?(extension)
          raise ValidationError.new({ @field_name => ["unsupported file extension .#{extension}"] })
        end
        # A name ending in .png must hold a PNG (and so on for the types whose bytes can be checked)
        claimed = EXTENSIONS.key(extension == "jpeg" ? "jpg" : extension)
        if extensions && !Array(extensions).empty? && claimed && detected_type != claimed
          raise ValidationError.new({ @field_name => ["content is not a .#{extension} file"] })
        end
        self
      end

      # Whether the bytes match the claimed Content-Type, for the types SIGNATURES knows (others: true)
      def content_matches_type?
        type = @content_type.split(";").first.to_s.strip.downcase
        return @bytes.start_with?("RIFF".b) && @bytes.byteslice(8, 4) == "WEBP".b if type == "image/webp"
        sigs = SIGNATURES[type]
        sigs.nil? || sigs.any? { |sig| @bytes.start_with?(sig) }
      end

      def save_to(path)
        FileUtils.mkdir_p(File.dirname(path))
        File.binwrite(path, @bytes)
        path
      end

      # Stores the file on a Lyn::Storage disk under "<dir>/<random>.<safe_extension>" and returns the key
      def store(disk, dir = "uploads")
        key = "#{dir.to_s.chomp('/')}/#{SecureRandom.hex(16)}.#{safe_extension}".delete_prefix("/")
        disk.put(key, @bytes)
      end

      def to_h
        {
          "field" => @field_name,
          "filename" => @filename,
          "content_type" => @content_type,
          "size" => size
        }
      end
    end
  end
end
