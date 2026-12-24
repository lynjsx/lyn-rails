# frozen_string_literal: true

module Lyn
  # The names of Lyn's source files. card.lynr and card.lrb are the same kind of file: a project may use either
  # extension, or both side by side. "extension" in lyn.json says which one the generators write.
  module SourceFile
    # The default first
    EXTENSIONS = %w[lynr lrb].freeze

    module_function

    def source?(path)
      name(path) != File.basename(path.to_s)
    end

    # The file's name without its folder and extension: ui/pages/index.lrb => index
    def name(path)
      base = File.basename(path.to_s)
      EXTENSIONS.each do |ext|
        return base[0...-(ext.length + 1)] if base.length > ext.length + 1 && base.end_with?(".#{ext}")
      end
      base
    end

    # The path without its extension: users/show.lrb => users/show
    def stem(path)
      dir, sep, = path.to_s.rpartition(File::SEPARATOR)
      "#{dir}#{sep}#{name(path)}"
    end

    # The component a file is named after: virtual_list.lynr and VirtualList.lrb => "VirtualList"
    def component(path)
      name(path).split(/[_-]+/).map { |part| part[0].to_s.upcase + part[1..].to_s }.join
    end

    # Every source file below a folder, in name order. (Links to files that aren't there are left out.)
    def in(dir)
      return [] unless Dir.exist?(dir)
      Dir.glob("**/*.{#{EXTENSIONS.join(',')}}", base: dir).select { |f| source?(f) }.sort
         .map { |f| File.expand_path(File.join(dir, f)) }.select { |f| File.file?(f) }
    end

    # Where a generator writes `name` in `dir`: the file that is there for this component, whichever extension it has (so a
    # component never gets a second file beside its first), else a new one with `extension`.
    def target(dir, name, extension = EXTENSIONS.first)
      wanted = component(name)
      there = Dir.exist?(dir) ? Dir.children(dir).sort.select { |f| source?(f) && component(f) == wanted } : []
      File.join(dir, there.first || "#{name}.#{extension}")
    end
  end
end
