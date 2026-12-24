# frozen_string_literal: true

require "etc"
require "fileutils"
require "tmpdir"

module Lyn
  class Studio
    # Folders that only this user can open, for what Studio keeps (mails, results of tasks, demos)
    module PrivateDir
      WINDOWS = RUBY_PLATFORM.match?(/mswin|mingw|cygwin/)

      module_function

      # Whether dir is a folder of this user's that nobody else can open. (Windows has no such modes: there it is in the
      # user's own folder)
      def private?(dir)
        stat = File.lstat(dir)
        stat.directory? && (WINDOWS || (stat.uid == Process.euid && (stat.mode & 0o077).zero?))
      rescue SystemCallError
        false
      end

      # dir, made if needed; nil when there can't be one
      def ensure(dir)
        FileUtils.mkdir_p(File.dirname(dir))
        begin
          Dir.mkdir(dir, 0o700)
        rescue Errno::EEXIST
          stat = File.lstat(dir)
          File.chmod(0o700, dir) if stat.directory? && stat.uid == Process.euid && !(stat.mode & 0o077).zero?
        end
        dir if private?(dir)
      rescue SystemCallError
        nil
      end

      # A folder for this user's temporary files, the same one for every process
      def temp(name)
        top = self.ensure(File.join(Dir.tmpdir, "lyn-ruby-#{WINDOWS ? Etc.getlogin : Process.euid}"))
        (top && self.ensure(File.join(top, name))) || raise(Lyn::Error, "There is no private folder for temporary files in #{Dir.tmpdir}")
      end
    end
  end
end
