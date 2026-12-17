# frozen_string_literal: true

require_relative "lib/lyn/version"

Gem::Specification.new do |spec|
  spec.name = "lyn-rails"
  spec.version = Lyn::VERSION
  spec.authors = ["Lyn Framework Contributors"]
  spec.summary = "Zero-dependency JSX-in-Ruby (.lynr) reactive components for Ruby on Rails & standalone Rack."
  spec.description = <<~DESC.strip
    Reclaiming Old Glory of Ruby on Rails. Write reactive UI components as typed Ruby methods with
    inline JSX (.lynr) compiled via Ruby's built-in Prism parser. Static components ship 0 bytes of
    JavaScript; event handlers call Ruby server functions over CSRF-protected RPC with zero
    async/await; reactive state(), context(), live() SSE subscriptions, and call() (with 0-100%
    upload progress) work inside Ruby on Rails or standalone via Rack with zero runtime gem
    dependencies and no Node.js required.
  DESC
  spec.homepage = "https://lynjsx.com/rails"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3.0"

  spec.metadata["source_code_uri"] = "https://github.com/lyn-framework/lyn-rails"
  spec.metadata["documentation_uri"] = "https://lynjsx.com/rails/docs"
  spec.metadata["changelog_uri"] = "https://github.com/lyn-framework/lyn-rails/releases"

  # No dotfiles: a .env, an editor's swap file or macOS's ._ files next to the sources must not be published
  spec.files = Dir.glob("{exe,lib,runtime/dist,docs}/**/*").select { |f| File.file?(f) } +
               %w[README.md LICENSE lyn-rails.gemspec]
  spec.bindir = "exe"
  spec.executables = ["lynr"]
  spec.require_paths = ["lib"]

  # Zero runtime dependencies! Uses Ruby's built-in Prism parser, JSON, Socket, Digest, OpenSSL, CGI.
  # Integrates automatically with Rails::Railtie / ActionView / ActiveRecord when Rails is present.
end
