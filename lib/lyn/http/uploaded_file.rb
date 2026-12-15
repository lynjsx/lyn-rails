# frozen_string_literal: true

require "fileutils"
require_relative "../errors"

module Lyn
  module Http
    # Represents a file uploaded via multipart/form-data (zero external dependencies).
    class UploadedFile
      attr_reader :field_name, :filename, :content_type, :bytes

      def initialize(field_name:, filename:, content_type:, bytes:)
        @field_name = field_name.to_s
        @filename = File.basename(filename.to_s)
        @content_type = (content_type || "application/octet-stream").to_s
        @bytes = bytes.to_s.b
      end

      def size
        @bytes.bytesize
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
        if extensions && !Array(extensions).empty? && !Array(extensions).map(&:downcase).include?(extension)
          raise ValidationError.new({ @field_name => ["unsupported file extension .#{extension}"] })
        end
        self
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
