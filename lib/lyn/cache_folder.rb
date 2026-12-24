# frozen_string_literal: true

require_relative "errors"

module Lyn
  # What `lynr clear` deletes. lyn.json's "cache" can name any folder, also one with the app or with somebody else's files
  # in it: a folder that holds something of the app is refused, one named .lyn-cache goes whole, and of any other only the
  # files that Lyn makes there. Links are removed, never followed.
  class CacheFolder
    NAME = ".lyn-cache"
    COMPILED = /\A.+\.[0-9a-f]{12}\.(rb|js)\z/m # what `lynr cache` writes (Project#write_cache!)
    # The names Lyn gives files, by folder, the innermost first. An app can have a compiled/ or studio/ too: what has
    # another name stays.
    OURS = {
      "compiled" => COMPILED,
      "studio/mail" => /\A(\d{16}-[0-9a-f]{8}\.json|[0-9a-f]{12}\.tmp)\z/,
      "studio/runs" => /\A\d{16}-[0-9a-f]{8}-[0-9a-f]{40}\.run\z/,
      "studio" => /\A(on\.json|schedule\.json|schedule\.lock|[0-9a-f]{12}\.tmp)\z/,
      "" => /\A(build\.bin(\.\d+)?|remote-ui-[0-9a-f]{64}\.json(\..+\.tmp)?)\z/
    }.freeze

    def self.clear(config)
      new(config).clear
    end

    def initialize(config)
      @config = config
      @stuck = []
    end

    # Raises ConfigError when nothing was deleted, and Error when something couldn't be
    def clear
      path = @config.cache_path
      begin
        real = File.realpath(path)
      rescue Errno::ENOENT
        return
      end
      held = held_by(real)
      refuse("holds #{held}") if held
      refuse("isn't a folder") unless File.directory?(real)

      if File.basename(real) == NAME
        children(real).each { |name| delete_tree(File.join(real, name)) }
      else
        OURS.each { |folder, names| delete_ours(real, folder, names) }
      end
      # (a link stays, and so does the folder it leads to)
      delete(real) if !File.symlink?(path) && children(real).empty?
      raise Error, "Couldn't delete #{Config.log_safe(@stuck.join(', '))}" if @stuck.any?
    end

    private

    def refuse(why)
      raise ConfigError, "lyn.json's \"cache\" is #{Config.log_safe(@config.cache_dir)}, which #{why}: nothing was deleted"
    end

    # What of the app is in this folder, or is this folder; nil when nothing is
    def held_by(folder)
      root = File.expand_path(@config.root)
      return "the app itself" if holds?(folder, root)
      own = [*@config.source_paths, @config.pages_path, @config.components_path, @config.public_path,
             File.expand_path((@config.migrations_dir || Config::DEFAULT_MIGRATIONS).to_s, root), @config.database_path,
             *%w[app storage lyn.json .git].map { |name| File.join(root, name) }]
      old = File.join(root, Config::OLD_MIGRATIONS)
      own << old if File.exist?(old)
      thing = own.compact.find { |path| holds?(folder, path) }
      thing && "the app's #{Config.log_safe(thing.delete_prefix("#{root}/"))}"
    end

    # Whether thing is this folder or lies in it, as written or with links resolved. The file system compares, so upper and
    # lower case count where they do there. A thing that doesn't exist yet counts by the folders above it that do.
    def holds?(folder, thing)
      above(thing).any? { |path| File.exist?(path) && above(File.realpath(path)).any? { |real| File.identical?(folder, real) } }
    end

    def above(path)
      out = [path]
      out << File.dirname(out.last) until File.dirname(out.last) == out.last
      out
    end

    def children(dir)
      Dir.children(dir)
    rescue SystemCallError
      @stuck << dir
      []
    end

    def delete_ours(top, folder, names)
      dir = top
      folder.split("/").each do |part|
        dir = File.join(dir, part)
        return if File.symlink?(dir) || !File.directory?(dir) # (Lyn makes no links)
      end
      children(dir).each do |name|
        path = File.join(dir, name)
        delete(path) if name.b.match?(names) && (File.symlink?(path) || !File.directory?(path))
      end
      delete(dir) if dir != top && Dir.empty?(dir)
    end

    # A file, a link, or a folder with all that is in it
    def delete_tree(path)
      if !File.symlink?(path) && File.directory?(path)
        before = @stuck.length
        children(path).each { |name| delete_tree(File.join(path, name)) }
        return if @stuck.length > before
      end
      delete(path)
    end

    def delete(path)
      !File.symlink?(path) && File.directory?(path) ? Dir.rmdir(path) : File.delete(path)
    rescue Errno::ENOENT
      nil
    rescue SystemCallError
      @stuck << path
    end
  end
end
