# frozen_string_literal: true

require "json"
require "digest"
require "fileutils"
require "net/http"
require "uri"
require "time"
require_relative "errors"
require_relative "source_file"

module Lyn
  # The UI kit (lib/lyn/ui_kit: lynr ui:list / ui:add, Studio's UI Kit) and shareable component bundles
  # (`lyn-ui/v1` .lyn-ui.json files: Studio's Export and Install).
  module UiKit
    class Error < Lyn::Error; end

    SCHEMA = "lyn-ui/v1"
    DIR = File.expand_path("ui_kit", __dir__)

    INFO = {
      "DataTable" => { "category" => "Data", "tags" => %w[table list sort search pagination] },
      "Pagination" => { "category" => "Navigation", "tags" => %w[pagination navigation ssr spa] },
      "VirtualList" => { "category" => "Data", "tags" => %w[virtual list performance scroll] }
    }.freeze

    # The most bytes of a component to install (compiling a megabyte takes ten seconds and most of a gigabyte), and the
    # longest name; the kit's own have a few thousand bytes
    MAX_SOURCE = 200_000
    MAX_NAME = 128

    module_function

    # [{name, version, category, description, tags, file}]
    def catalog
      SourceFile.in(DIR).map do |file|
        name = SourceFile.name(file)
        info = INFO.fetch(name, { "category" => "General", "tags" => [] })
        { "name" => name, "version" => "1.0.0", "category" => info["category"],
          "description" => File.foreach(file, encoding: "UTF-8").first.to_s.delete_prefix("#").strip,
          "tags" => info["tags"], "file" => file }
      end
    end

    # Copies a kit component into dest_dir as <Name>.<extension>; the path written
    def add(component, dest_dir, overwrite: false, extension: SourceFile::EXTENSIONS.first)
      found = catalog.find { |c| c["name"].casecmp?(component.to_s) }
      raise Error, "Unknown UI component '#{component}'. Available: #{catalog.map { |c| c['name'] }.join(', ')}" unless found
      path = SourceFile.target(dest_dir, found["name"], extension)
      write_new(path, File.read(found["file"], encoding: "UTF-8"), overwrite)
      path
    end

    # A project's source file as a lyn-ui/v1 bundle (it must compile and hold a component). requires: the components of
    # other files that it uses, which an app needs as well
    def export(file, meta = {}, requires: [])
      raise Error, "Component file not found: #{file}" unless File.file?(file)
      source = File.read(file, encoding: "UTF-8")
      components = compile!(source, file)
      raise Error, "No Lyn components found in #{file}" if components.empty?
      name = sanitize_name(meta["name"].to_s.empty? ? SourceFile.component(file) : meta["name"])
      {
        "schema" => SCHEMA,
        "name" => name,
        "version" => meta["version"].to_s.empty? ? "1.0.0" : meta["version"].to_s,
        "description" => meta["description"].to_s.empty? ? "Shareable Lyn UI component (#{name})" : meta["description"].to_s,
        "author" => meta["author"].to_s,
        "license" => meta["license"].to_s.empty? ? "MIT" : meta["license"].to_s,
        "tags" => Array(meta["tags"] || ["lyn-ui"]),
        "components" => components,
        "source" => source
      }.merge(requires.empty? ? {} : { "requires" => requires })
    end

    # Installs a bundle (its JSON text) into dest_dir as <Name>.<extension>, after checking that it compiles. have: whether the
    # app has a component of this name, to check what the bundle requires
    def install(json, dest_dir, overwrite: false, have: nil, extension: SourceFile::EXTENSIONS.first)
      bundle = begin
        JSON.parse(json.to_s, max_nesting: 32)
      rescue JSON::ParserError => e
        raise Error, "Invalid .lyn-ui.json bundle: #{e.message}"
      end
      raise Error, "Unsupported UI bundle schema (expected #{SCHEMA})" unless bundle.is_a?(Hash) && bundle["schema"] == SCHEMA
      %w[name source].each { |k| raise Error, "The UI bundle's \"#{k}\" must be text" unless bundle.fetch(k, "").is_a?(String) }
      name = sanitize_name(bundle["name"].to_s)
      source = bundle["source"].to_s
      raise Error, "UI bundle is missing component source" if source.empty?
      check_new!(source, name)
      missing = have ? Array(bundle["requires"]).grep(String).reject { |needed| have.call(needed) } : []
      raise Error, "#{name} needs #{missing.join(', ')}, which this app doesn't have: install that first" if missing.any?
      path = SourceFile.target(dest_dir, name, extension)
      write_new(path, source, overwrite)
      path
    end

    # The component names in source; raises when it doesn't compile
    def compile!(source, file)
      cf = Compiler::FileCompiler.compile_source(source, file: file)
      cf.components.map(&:name)
    rescue CompileError, SyntaxError => e
      raise Error, "It doesn't compile: #{e.message}"
    end

    # What someone else wrote, before it goes into the app
    def check_new!(source, name)
      raise Error, "#{name} is larger than #{MAX_SOURCE} bytes, the most a component to install may have" if source.bytesize > MAX_SOURCE
      compile!(source, "#{name}.lynr")
    end

    # Never through a symbolic link: that would change a file outside the folder the component goes to
    def write_new(path, contents, overwrite)
      raise Error, "#{path} is a symbolic link; not writing through it" if File.symlink?(path)
      begin
        FileUtils.mkdir_p(File.dirname(path))
      rescue Errno::EEXIST
        raise Error, "Can't write #{path}: a file is where its folder would be"
      end
      return replace(path, contents) if overwrite
      # EXCL creates the file or fails: of two installs at once, one writes it and the other says it exists
      File.open(path, File::WRONLY | File::CREAT | File::EXCL) { |f| f.write(contents) }
    rescue Errno::EEXIST
      raise Error, "Component already exists: #{path} (pass force to overwrite)"
    rescue SystemCallError => e
      raise Error, "Can't write #{path}: #{e.message.sub(/ @ .*/, '')}"
    end

    # The whole file or none of it, for whoever reads it meanwhile
    def replace(path, contents)
      temp = "#{path}.#{Process.pid}.#{Thread.current.object_id}.tmp"
      File.open(temp, File::WRONLY | File::CREAT | File::EXCL) { |f| f.write(contents) }
      File.rename(temp, path)
    rescue SystemCallError
      FileUtils.rm_f(temp)
      raise
    end

    def sanitize_name(name)
      raise Error, "Invalid component name: '#{name}'" if name.include?("/") || name.include?("\\") || name.include?("..")
      clean = name.gsub(/[^A-Za-z0-9_]/, "")
      raise Error, "Invalid component name: '#{name}'" if clean.empty? || !clean[0].match?(/[A-Za-z]/)
      raise Error, "A component name of #{clean.length} characters: #{MAX_NAME} is the most" if clean.length > MAX_NAME
      clean[0].upcase + clean[1..]
    end
  end

  # The Online Component Explorer: Lyn UI components in a GitHub repository (default lynjsx/ruby-components), one folder
  # each: components/[<Category>/]<Name>/{component/<Name>.lynr, demo/Demo.lynr, docs/README.md, faq/FAQ.md, preview/*},
  # or a registry.json at the root listing them.
  #
  # Every call resolves the branch to a commit first and reads files at that commit, so the files of one listing,
  # preview or install come from the same commit. Installs are recorded in lyn-ui.lock.json at the project root
  # (repo, branch, commit, and the sha256 of the source and of the installed file); installing again at a recorded
  # commit must give the same bytes. Only HTTPS to GitHub, no redirects, at most 5 MB a file. (lyn-php: RemoteRegistry)
  module UiRemote
    class Error < Lyn::Error; end

    DEFAULT_REPO = "lynjsx/ruby-components"
    DEFAULT_BRANCH = "main"
    MAX_BYTES = 5 * 1024 * 1024
    CACHE_TTL = 300
    COMMIT_TTL = 60
    LOCK_FILE = "lyn-ui.lock.json"

    class << self
      # A callable(url) => {status:, body:} used instead of the network (tests)
      attr_accessor :fetcher

      def reset!
        @fetcher = nil
        @commits = {}
      end

      def list(repo = DEFAULT_REPO, branch = DEFAULT_BRANCH, cache_dir: nil, refresh: false)
        repo = validate_repo(repo)
        branch = validate_branch(branch)
        cache_file = cache_dir && File.join(cache_dir, "remote-ui-#{Digest::SHA256.hexdigest("#{repo}@#{branch}")}.json")
        if !refresh && cache_file && File.file?(cache_file) && Time.now - File.mtime(cache_file) < CACHE_TTL
          cached = JSON.parse(File.read(cache_file, encoding: "UTF-8")) rescue nil
          return cached.merge("cached" => true) if cached.is_a?(Hash) && cached["items"].is_a?(Array) && cached["items"].all?(Hash)
        end

        commit = resolve_commit(repo, branch)
        result = commit ? list_at(repo, branch, commit) : finalize(repo, branch, "github", [], nil)
        keep(cache_file, result) if cache_file
        result
      end

      # (a project folder that can't be written to only means that the next listing asks GitHub again)
      def keep(cache_file, result)
        FileUtils.mkdir_p(File.dirname(cache_file))
        UiKit.replace(cache_file, JSON.generate(result))
      rescue SystemCallError, IOError
        nil
      end
      private :keep

      # A file's text at the branch's commit (branch may be a commit SHA)
      def preview(file, repo = DEFAULT_REPO, branch = DEFAULT_BRANCH)
        repo = validate_repo(repo)
        branch = validate_branch(branch)
        file = file.to_s.delete_prefix("/")
        raise Error, "Invalid remote component file path: '#{file}'" unless asset_file?(file)
        commit = resolve_commit(repo, branch)
        raise Error, "#{repo} has no branch or commit '#{branch}'" unless commit
        url = raw_url(repo, commit, file)
        resp = fetch(url)
        raise Error, "Could not fetch #{file} from #{repo} (HTTP #{resp[:status]})" unless resp[:status] == 200
        body = resp[:body].to_s.dup.force_encoding(Encoding::UTF_8)
        pinned = { "repo" => repo, "branch" => branch, "commit" => commit, "url" => url,
                   "sha256" => Digest::SHA256.hexdigest(resp[:body].to_s) }
        if file.end_with?(".lyn-ui.json")
          bundle = JSON.parse(body) rescue nil
          src = bundle.is_a?(Hash) && bundle["source"].is_a?(String) ? bundle["source"] : body
          return { "file" => file, "kind" => "bundle", "source" => src, "bundle" => bundle.is_a?(Hash) ? bundle : nil }.merge(pinned)
        end
        { "file" => file, "kind" => file.end_with?(".md") ? "markdown" : "lyn", "source" => body, "bundle" => nil }.merge(pinned)
      end

      # Installs a component file into dest_dir and records it in the lock file. commit: install that commit of
      # branch (the one a listing was read at). {path, repo, branch, commit, file, sourceSha256, sha256, lockFile}
      def install_pinned(file, dest_dir, **options)
        INSTALLING.synchronize { install_one(file, dest_dir, **options) } # (each reads the lock file and writes it back)
      end

      INSTALLING = Mutex.new
      private_constant :INSTALLING

      def install_one(file, dest_dir, repo: DEFAULT_REPO, branch: DEFAULT_BRANCH, overwrite: false, commit: nil, lock_file: nil, have: nil, extension: SourceFile::EXTENSIONS.first)
        file = file.to_s.delete_prefix("/")
        raise Error, "Only .#{SourceFile::EXTENSIONS.join(', .')} or .lyn-ui.json component files can be installed: '#{file}'" unless component_file?(file)
        raise Error, "Not a commit SHA: '#{commit}'" if commit && !commit_sha?(commit)
        pv = preview(file, repo, commit || branch)
        pv["branch"] = validate_branch(branch) if commit
        lock_file ||= File.join(project_root(dest_dir), LOCK_FILE)
        lock = read_lock(lock_file)
        lock["components"].each_value do |entry|
          next unless entry["repo"] == pv["repo"] && entry["file"] == file && entry["commit"] == pv["commit"]
          next if entry["sourceSha256"] == pv["sha256"]
          raise Error, "#{file} from #{pv['repo']}@#{pv['commit']} doesn't match the sha256 in #{lock_file}: the download " \
                       "was changed on the way, nothing was installed"
        end
        path = if pv["kind"] == "bundle"
                 UiKit.install(pv["bundle"] ? JSON.generate(pv["bundle"]) : pv["source"], dest_dir, overwrite: overwrite, have: have, extension: extension)
               else
                 name = UiKit.sanitize_name(SourceFile.name(file))
                 UiKit.check_new!(pv["source"], name)
                 target = SourceFile.target(dest_dir, name, extension)
                 UiKit.write_new(target, pv["source"], overwrite)
                 target
               end
        installed = {
          "repo" => pv["repo"], "branch" => pv["branch"], "commit" => pv["commit"], "file" => file, "url" => pv["url"],
          "sourceSha256" => pv["sha256"], "sha256" => Digest::SHA256.file(path).hexdigest,
          "installedAt" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")
        }
        lock["components"][lock_key(lock_file, path)] = installed
        lock["components"] = lock["components"].sort.to_h
        begin
          UiKit.replace(lock_file, JSON.pretty_generate(lock) + "\n")
        rescue SystemCallError => e
          raise Error, "Installed #{path}, but could not write #{lock_file}: #{e.message.sub(/ @ .*/, '')}"
        end
        { "path" => path }.merge(installed).merge("lockFile" => lock_file)
      end
      private :install_one

      def resolve_commit(repo, branch)
        repo = validate_repo(repo)
        branch = validate_branch(branch)
        return branch.downcase if commit_sha?(branch)
        @commits ||= {}
        key = "#{repo}@#{branch}"
        hit = @commits[key]
        return hit[0] if hit && Time.now.to_f - hit[1] < COMMIT_TTL
        resp = fetch("https://api.github.com/repos/#{repo}/commits/#{branch}")
        # 404: no such repository or branch; 409: an empty repository; 422: no commit for that name
        return nil if [404, 409, 422].include?(resp[:status])
        raise Error, "#{repo} has moved on GitHub: use its current owner/name" if [301, 302, 307, 308].include?(resp[:status])
        sha = resp[:status] == 200 ? (JSON.parse(resp[:body].to_s)["sha"] rescue nil) : nil
        raise Error, "Could not resolve #{repo}@#{branch} to a commit (HTTP #{resp[:status]})" unless sha.is_a?(String) && commit_sha?(sha)
        @commits[key] = [sha.downcase, Time.now.to_f]
        sha.downcase
      end

      # What a component file of a repository is called: without .lyn-ui.json, or a source file's extension
      def name_of(file)
        SourceFile.name(File.basename(file.to_s).delete_suffix(".lyn-ui.json"))
      end

      def commit_sha?(ref)
        ref.to_s.match?(/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/i)
      end

      private

      def list_at(repo, branch, commit)
        reg = fetch(raw_url(repo, commit, "registry.json"))
        if reg[:status] == 200
          data = JSON.parse(reg[:body].to_s) rescue nil
          if data
            raw = data.is_a?(Hash) && data["components"].is_a?(Array) ? data["components"] : (data.is_a?(Array) ? data : [])
            items = raw.filter_map { |entry| registry_item(entry, repo, commit) }
            return finalize(repo, branch, "registry.json", items, commit)
          end
        end
        tree = fetch("https://api.github.com/repos/#{repo}/git/trees/#{commit}?recursive=1")
        return finalize(repo, branch, "github", [], commit) if [404, 409].include?(tree[:status])
        raise Error, "Could not query GitHub repository #{repo} (HTTP #{tree[:status]})" unless tree[:status] == 200
        blobs = Array((JSON.parse(tree[:body].to_s)["tree"] rescue nil)).filter_map do |n|
          n["path"] if n.is_a?(Hash) && n["type"] == "blob" && n["path"].is_a?(String)
        end
        finalize(repo, branch, "github-tree", tree_items(blobs, repo, commit), commit)
      end

      # What a registry says as text; anything that isn't text or a number is as if it weren't there
      def text(value, default = "")
        value.is_a?(String) || value.is_a?(Numeric) ? value.to_s : default
      end

      def registry_item(entry, repo, commit)
        return nil unless entry.is_a?(Hash) && entry["file"].is_a?(String)
        file = entry["file"].delete_prefix("/")
        return nil unless component_file?(file)
        pick = ->(k, test) { v = entry[k]; v.is_a?(String) && send(test, v.delete_prefix("/")) ? v.delete_prefix("/") : nil }
        image = pick.call("image", :image_file?)
        contrib = entry["contributor"].is_a?(Hash) ? entry["contributor"] : {}
        {
          "name" => text(entry["name"], UiRemote.name_of(file)),
          "version" => text(entry["version"], "1.0.0"),
          "description" => text(entry["description"]),
          "category" => text(entry["category"], "General"),
          "author" => text(contrib["name"] || entry["author"], repo.split("/").first),
          "website" => http_url(text(contrib["website"] || entry["website"])),
          "contributedAt" => text(contrib["date"] || entry["contributedAt"] || entry["date"]),
          "tags" => (entry["tags"].is_a?(Array) ? entry["tags"] : []).map { |t| text(t) }.reject(&:empty?),
          "file" => file, "demo" => pick.call("demo", :asset_file?), "docs" => pick.call("docs", :asset_file?),
          "faq" => pick.call("faq", :asset_file?), "image" => image,
          "imageUrl" => image && raw_url(repo, commit, image),
          "kind" => file.end_with?(".lyn-ui.json") ? "bundle" : "lyn"
        }
      end

      SECTIONS = %w[component demo docs faq preview].freeze

      def tree_items(blobs, repo, commit)
        grouped = {}
        standalone = []
        blobs.each do |path|
          if (m = path.match(%r{\Acomponents/([A-Za-z0-9_-]+)/([A-Za-z0-9_-]+)/(component|demo|docs|faq|preview)/(.+)\z}))
            category = m[1].tr("-_", "  ").split.map(&:capitalize).join(" ")
            key = "#{category}/#{m[2]}"
            name = m[2]
            section = m[3]
          elsif (m = path.match(%r{\A(?:components/)?([A-Za-z0-9_-]+)/(component|demo|docs|faq|preview)/(.+)\z}))
            category = "Components"
            key = name = m[1]
            section = m[2]
          else
            standalone << path if component_file?(path)
            next
          end
          g = (grouped[key] ||= { "name" => name, "category" => category })
          slot = section == "component" ? "file" : section == "preview" ? "image" : section
          ok = case section
               when "component" then component_file?(path)
               when "preview" then image_file?(path)
               else asset_file?(path)
               end
          g[slot] ||= path if ok
        end
        owner = repo.split("/").first
        items = grouped.values.select { |g| g["file"] }.map do |g|
          bundle = g["file"].end_with?(".lyn-ui.json")
          tags = [g["category"].downcase, bundle ? "bundle" : "lyn"]
          %w[demo docs faq].each { |k| tags << k if g[k] }
          { "name" => g["name"], "version" => "1.0.0", "description" => "Component package from #{repo}",
            "category" => g["category"], "author" => owner, "website" => "https://github.com/#{owner}", "contributedAt" => "",
            "tags" => tags.uniq, "file" => g["file"], "demo" => g["demo"], "docs" => g["docs"], "faq" => g["faq"],
            "image" => g["image"], "imageUrl" => g["image"] && raw_url(repo, commit, g["image"]),
            "kind" => bundle ? "bundle" : "lyn" }
        end
        standalone.each do |file|
          bundle = file.end_with?(".lyn-ui.json")
          dir = File.dirname(file)
          category = dir == "." ? "General" : File.basename(dir).capitalize
          items << { "name" => UiRemote.name_of(file), "version" => "1.0.0",
                     "description" => "Component from #{repo} (#{file})", "category" => category, "author" => owner,
                     "website" => "https://github.com/#{owner}", "contributedAt" => "",
                     "tags" => [category.downcase, bundle ? "bundle" : "lyn"], "file" => file, "demo" => nil,
                     "docs" => nil, "faq" => nil, "image" => nil, "imageUrl" => nil, "kind" => bundle ? "bundle" : "lyn" }
        end
        items
      end

      def finalize(repo, branch, source, items, commit)
        {
          "repo" => repo, "branch" => branch, "commit" => commit, "source" => source, "empty" => items.empty?,
          "cached" => false,
          "categories" => items.map { |i| i["category"].to_s }.reject(&:empty?).uniq.sort,
          "tags" => items.flat_map { |i| Array(i["tags"]).map { |t| t.to_s.strip.downcase } }.reject(&:empty?).uniq.sort,
          "items" => items
        }
      end

      def read_lock(lock_file)
        return { "lockfileVersion" => 1, "components" => {} } unless File.file?(lock_file)
        lock = JSON.parse(File.read(lock_file, encoding: "UTF-8")) rescue nil
        # Never overwrite a lock file that can't be read: it is the record of what was installed
        raise Error, "#{lock_file} is not a Lyn UI lock file" unless lock.is_a?(Hash) && lock["components"].is_a?(Hash)
        { "lockfileVersion" => 1, "components" => lock["components"] }
      end

      def lock_key(lock_file, path)
        base = "#{File.realpath(File.dirname(lock_file))}/"
        full = File.realpath(path)
        full.start_with?(base) ? full.delete_prefix(base) : full
      end

      # The nearest folder at or above dir with lyn.json or a Gemfile, else dir
      def project_root(dir)
        cur = File.expand_path(dir)
        cur = File.dirname(cur) until File.directory?(cur) || File.dirname(cur) == cur
        loop do
          return cur if %w[lyn.json Gemfile].any? { |m| File.file?(File.join(cur, m)) }
          return File.expand_path(dir) if File.dirname(cur) == cur
          cur = File.dirname(cur)
        end
      end

      def validate_repo(repo)
        repo = repo.to_s.strip
        # (. and .. would be read as folders of the address)
        unless repo.match?(%r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}) && repo.split("/").none? { |part| part.match?(/\A\.+\z/) }
          raise Error, "Invalid GitHub repository format '#{repo}' (expected owner/repo)"
        end
        repo
      end

      def validate_branch(branch)
        branch = branch.to_s.strip
        if branch.empty? || branch.include?("..") || !branch.match?(%r{\A[A-Za-z0-9_./-]+\z})
          raise Error, "Invalid branch name: '#{branch}'"
        end
        branch
      end

      def safe_path?(file)
        !file.empty? && !file.start_with?("/") && !file.include?("..") && !file.include?("\\")
      end

      def component_file?(file)
        safe_path?(file) && (SourceFile.source?(file) || file.end_with?(".lyn-ui.json"))
      end

      def asset_file?(file)
        component_file?(file) || (safe_path?(file) && file.end_with?(".md"))
      end

      def image_file?(file)
        safe_path?(file) && file.match?(/\.(svg|png|jpe?g|webp)\z/i)
      end

      def http_url(url)
        url = url.to_s.strip
        url unless url.start_with?("/") || Http::Response.address(url).nil?
      end

      # The file's raw.githubusercontent.com address, its name encoded: a ? or # would otherwise end the path
      def raw_url(repo, ref, file)
        "https://raw.githubusercontent.com/#{repo}/#{ref}/#{file.split('/').map { |p| URI.encode_www_form_component(p).gsub('+', '%20') }.join('/')}"
      end

      def fetch(url)
        resp = @fetcher ? @fetcher.call(url) : download(url)
        return resp unless [403, 429].include?(resp[:status])
        raise Error, "GitHub refused the request (HTTP #{resp[:status]}): without an account it answers 60 an hour from one address. " \
                     "Wait a while and refresh"
      end

      def download(url)
        uri = URI(url)
        raise Error, "Only HTTPS to GitHub" unless uri.scheme == "https" && %w[api.github.com raw.githubusercontent.com].include?(uri.host)
        last = { status: 503, body: "" }
        3.times do |attempt|
          begin
            last = get_once(uri)
          rescue Error # (too large: asking again doesn't change that)
            raise
          rescue StandardError => e
            raise Error, "Could not reach GitHub (#{uri.host}): #{e.message}" if attempt == 2
            sleep(0.15 * (attempt + 1))
            next
          end
          return last unless [502, 503, 504].include?(last[:status])
          sleep(0.15 * (attempt + 1)) if attempt < 2
        end
        last
      end

      # No redirects: a file and its commit are read from GitHub itself or not at all
      def get_once(uri)
        Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 8, read_timeout: 8) do |http|
          req = Net::HTTP::Get.new(uri)
          req["User-Agent"] = "lyn-studio"
          req["Accept"] = "application/vnd.github+json"
          http.request(req) do |res|
            body = +""
            res.read_body do |chunk|
              body << chunk
              raise Error, "#{uri} is larger than #{MAX_BYTES} bytes" if body.bytesize > MAX_BYTES
            end
            return { status: res.code.to_i, body: body }
          end
        end
      end
    end
  end
end
