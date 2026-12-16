# frozen_string_literal: true

require "openssl"
require "base64"
require "json"
require "securerandom"
require "cgi"
require_relative "errors"

module Lyn
  # Zero-dependency Auth, PBKDF2 password hashing, HMAC-SHA256 signed sessions,
  # CSRF verification, OAuth 2.0 PKCE helper, and Rack/Lyn middleware.
  module Auth
    class << self
      attr_writer :secret

      # The key sessions are signed with: Auth.secret = ..., else LYN_APP_SECRET. A missing secret raises in
      # production (a default everyone knows would let anyone sign {"role":"admin"}); elsewhere a random one is
      # made for this process, so sessions last until it restarts.
      def secret
        return @secret if @secret && !@secret.to_s.empty?
        env_secret = ENV["LYN_APP_SECRET"].to_s
        return @secret = env_secret unless env_secret.empty?
        if production?
          raise Lyn::Error, "LYN_APP_SECRET is not set: set it (or Lyn::Auth.secret) to a long random value"
        end
        unless @warned_secret
          @warned_secret = true
          warn "[lyn-rails] LYN_APP_SECRET is not set: signing sessions with a random key until this process exits"
        end
        @secret = SecureRandom.hex(32)
      end

      def production?
        %w[LYN_ENV APP_ENV RAILS_ENV RACK_ENV].any? { |k| ENV[k].to_s.downcase == "production" }
      end

      def configure(
        table_name: nil,
        id_column: nil,
        password_column: nil,
        login_redirect: nil,
        current_user_resolver: nil,
        users_provider: nil
      )
        @table_name = table_name.to_s unless table_name.nil?
        @id_column = id_column.to_s unless id_column.nil?
        @password_column = password_column.to_s unless password_column.nil?
        @login_redirect = login_redirect.to_s unless login_redirect.nil?
        @current_user_resolver = current_user_resolver unless current_user_resolver.nil?
        @users_provider = users_provider unless users_provider.nil?
        clear_cache!
        self
      end

      def table_name
        @table_name || "users"
      end

      def id_column
        @id_column || "id"
      end

      def password_column
        @password_column || "password_hash"
      end

      def login_redirect
        @login_redirect || "/login"
      end

      def users_provider
        @users_provider
      end

      def define_gate(ability, &block)
        @gates ||= {}
        @gates[ability.to_s] = block
        clear_cache!
      end

      def gates
        @gates ||= {}
      end

      def gate?(ability)
        gates.key?(ability.to_s)
      end

      def current_user
        return Thread.current[:lyn_current_user] if Thread.current[:lyn_current_user_set]
        @current_user_resolver ? @current_user_resolver.call : nil
      end
      alias user current_user

      def current_user=(user)
        Thread.current[:lyn_current_user_set] = !user.nil?
        Thread.current[:lyn_current_user] = user
        clear_cache!
        user
      end

      def with_user(user)
        prev_set = Thread.current[:lyn_current_user_set]
        prev = Thread.current[:lyn_current_user]
        Thread.current[:lyn_current_user_set] = true
        Thread.current[:lyn_current_user] = user
        clear_cache!
        yield
      ensure
        Thread.current[:lyn_current_user_set] = prev_set
        Thread.current[:lyn_current_user] = prev
        clear_cache!
      end

      def login(user)
        Thread.current[:lyn_current_user_set] = true
        Thread.current[:lyn_current_user] = user
        clear_cache!
        user
      end

      def logout
        Thread.current[:lyn_current_user_set] = nil
        Thread.current[:lyn_current_user] = nil
        clear_cache!
        nil
      end

      def check?
        !current_user.nil?
      end

      def clear_cache!
        Lyn::Permissions.clear_cache! if defined?(Lyn::Permissions)
      end

      def reset!
        @gates = {}
        @table_name = nil
        @id_column = nil
        @password_column = nil
        @login_redirect = nil
        @current_user_resolver = nil
        @users_provider = nil
        Thread.current[:lyn_current_user_set] = nil
        Thread.current[:lyn_current_user] = nil
        clear_cache!
      end

      # Lists accounts from DB users table or configured users_provider (excluding password hashes).
      def impersonatable_accounts(limit = 50)
        rows = if @users_provider
                 Array(@users_provider.call(limit))
               elsif defined?(Lyn::Db) && Lyn::Db.connected? && Lyn::Db.table_exists?(table_name)
                 Lyn::Db.table(table_name).order_by(id_column, :asc).limit(limit).get
               else
                 []
               end
        rows.filter_map do |row|
          next unless row.is_a?(Hash)
          clean = row.transform_keys(&:to_s)
          clean.delete(password_column)
          clean.delete("password")
          clean.delete("password_hash")
          clean
        end
      rescue StandardError
        []
      end

      # Checks whether the current (or given) user has `ability`.
      # Explicit gates registered via `Auth.define_gate` take precedence; otherwise falls back to
      # `Auth.allowed?` and `Lyn::Permissions.allowed?`.
      def can?(ability, user = :__current__)
        target = user == :__current__ ? current_user : user
        want = ability.to_s
        return false if want.empty?

        if (gate = gates[want])
          return !!gate.call(target)
        end

        return true if allowed?(target, want)
        return true if defined?(Lyn::Permissions) && Lyn::Permissions.allowed?(want, target)
        false
      end

      # Whether user may do what `auth "ability"` asks. Checked in order: explicit gate; user.can?(ability);
      # abilities / role (hash keys or methods); admin? / role "admin"; Lyn::Permissions RBAC fallback.
      # Anything else is denied: a user object that says nothing about abilities gets none.
      def allowed?(user, ability)
        want = ability.to_s
        if !want.empty? && (gate = gates[want])
          return !!gate.call(user)
        end
        return false if user.nil?
        return true if ability.nil? || want.empty?

        return !!user.can?(want) if user.respond_to?(:can?)

        abilities = read_attr(user, :abilities)
        return true if abilities && Array(abilities).map(&:to_s).include?(want)

        role = read_attr(user, :role)
        roles = Array(read_attr(user, :roles)).map(&:to_s)
        roles << role.to_s if role
        return true if roles.include?(want) || roles.include?("admin")
        return true if user.respond_to?(:admin?) && user.admin? == true
        return true if defined?(Lyn::Permissions) && Lyn::Permissions.allowed?(want, user)

        false
      end

      # PBKDF2-HMAC-SHA256 password hashing (stdlib OpenSSL)
      def hash_password(password, iterations: 100_000)
        salt = SecureRandom.hex(16)
        dk = OpenSSL::KDF.pbkdf2_hmac(password.to_s, salt: salt, iterations: iterations, length: 32, hash: "sha256")
        "pbkdf2$#{iterations}$#{salt}$#{dk.unpack1('H*')}"
      end

      def verify_password(password, stored)
        parts = stored.to_s.split("$")
        return false unless parts.length == 4 && parts[0] == "pbkdf2"
        iterations = parts[1].to_i
        salt = parts[2]
        expected_hex = parts[3]
        dk = OpenSSL::KDF.pbkdf2_hmac(password.to_s, salt: salt, iterations: iterations, length: 32, hash: "sha256")
        secure_compare(dk.unpack1("H*"), expected_hex)
      rescue StandardError
        false
      end

      # Signed stateless session token (HMAC-SHA256 with expiry)
      def encode_session(payload, ttl: 86_400)
        data = payload.merge("_exp" => Time.now.to_i + ttl.to_i)
        b64 = Base64.urlsafe_encode64(JSON.generate(data), padding: false)
        sig = OpenSSL::HMAC.hexdigest("SHA256", secret, b64)
        "#{b64}.#{sig}"
      end

      def decode_session(token)
        b64, sig = token.to_s.split(".", 2)
        return nil if b64.nil? || sig.nil? || b64.empty? || sig.empty?
        expected = OpenSSL::HMAC.hexdigest("SHA256", secret, b64)
        return nil unless secure_compare(sig, expected)
        parsed = JSON.parse(Base64.urlsafe_decode64(b64))
        return nil if parsed["_exp"] && Time.now.to_i > parsed["_exp"].to_i
        parsed
      rescue StandardError
        nil
      end

      def read_attr(user, name)
        if user.is_a?(Hash)
          user.key?(name.to_s) ? user[name.to_s] : user[name]
        elsif user.respond_to?(name)
          user.public_send(name)
        end
      end
      private :read_attr

      def generate_csrf_token
        SecureRandom.urlsafe_base64(24)
      end

      def verify_csrf(session_token, provided_token)
        return false if session_token.to_s.empty? || provided_token.to_s.empty?
        secure_compare(session_token.to_s, provided_token.to_s)
      end

      def secure_compare(a, b)
        a = a.to_s
        b = b.to_s
        return false unless a.bytesize == b.bytesize
        OpenSSL.fixed_length_secure_compare(a, b)
      rescue NoMethodError
        l = a.unpack("C*")
        r = b.unpack("C*")
        res = 0
        l.zip(r) { |x, y| res |= x ^ y }
        res.zero?
      end

      # OAuth 2.0 PKCE helpers (Google, GitHub, Auth0, etc.)
      def pkce_pair
        verifier = SecureRandom.urlsafe_base64(32)
        challenge = Base64.urlsafe_encode64(OpenSSL::Digest::SHA256.digest(verifier), padding: false)
        { verifier: verifier, challenge: challenge, method: "S256" }
      end

      def oauth_authorize_url(endpoint:, client_id:, redirect_uri:, scope: "openid email profile", state: nil, code_challenge: nil)
        params = {
          "response_type" => "code",
          "client_id" => client_id,
          "redirect_uri" => redirect_uri,
          "scope" => scope
        }
        params["state"] = state if state
        if code_challenge
          params["code_challenge"] = code_challenge
          params["code_challenge_method"] = "S256"
        end
        qs = params.map { |k, v| "#{CGI.escape(k)}=#{CGI.escape(v.to_s)}" }.join("&")
        "#{endpoint}?#{qs}"
      end

      # Session-cookie middleware that hydrates `req.user` automatically
      def session_middleware(cookie_name: "lyn_session")
        lambda do |req, next_fn|
          cookie_hdr = req.header("cookie").to_s
          if (m = cookie_hdr.match(/(?:^|;\s*)#{Regexp.escape(cookie_name)}=([^;]+)/))
            data = decode_session(m[1])
            req.user = data if data
          end
          next_fn.call(req)
        end
      end
    end
  end
end
