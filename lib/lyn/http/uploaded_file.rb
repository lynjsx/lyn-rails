# frozen_string_literal: true

require "fileutils"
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
        base = "" if base == "." || base == ".."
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

      def extension
        File.extname(@filename).delete_prefix(".").downcase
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
