# bootstrap.rb — loaded once at startup
Lyn::Env.load(File.expand_path(".env", __dir__))
require "json"
require_relative "lib/dataset"
require_relative "lib/stores"
require_relative "lib/parsers"

Lyn::Live.channel("board")
Lyn::Live.channel("ticker")
Lyn::Live.channel("private") { |user| !user.nil? }
