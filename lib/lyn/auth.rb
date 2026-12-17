# frozen_string_literal: true

require "openssl"
require "json"
require "securerandom"
require "cgi"
require_relative "errors"
require_relative "config"
require_relative "cache"

module Lyn
  # Zero-dependency Auth, PBKDF2 password hashing, HMAC-SHA256 signed sessions,
  # CSRF verification, OAuth 2.0 PKCE helper, and Rack/Lyn middleware.
  module Auth
    class << self
      attr_writer :secret

      MIN_SECRET_BYTES = 32

      # The key sessions are signed with: Auth.secret = ..., else LYN_APP_SECRET. A missing secret, or one shorter
      # than 32 bytes, raises in production (a default everyone knows, or a guessable one, would let anyone sign
      # {"role":"admin"}); elsewhere a random one is made for this process, so sessions last until it restarts.
      def secret
        if @secret && !@secret.to_s.empty?
          check_secret_strength!(@secret.to_s)
          return @secret
        end
        env_secret = ENV["LYN_APP_SECRET"].to_s
        unless env_secret.empty?
          check_secret_strength!(env_secret)
          return @secret = env_secret
        end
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
        Lyn::Config.production?
      end

      def check_secret_strength!(value)
        return unless production? && value.bytesize < MIN_SECRET_BYTES
        raise Lyn::Error, "LYN_APP_SECRET is too short: use at least #{MIN_SECRET_BYTES} random bytes " \
                          "(ruby -rsecurerandom -e 'puts SecureRandom.hex(32)')"
      end
      private :check_secret_strength!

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
        # While a Rails controller or view renders a component (Lyn::Rails::UserLookup)
        if (loader = Thread.current[:lyn_user_loader])
          return loader.call
        end
        @current_user_resolver ? @current_user_resolver.call : nil
      end
      alias user current_user

      def current_user=(user)
        Thread.current[:lyn_user_scoped] = nil
        Thread.current[:lyn_current_user_set] = !user.nil?
        Thread.current[:lyn_current_user] = user
        clear_cache!
        user
      end

      def with_user(user)
        prev_set = Thread.current[:lyn_current_user_set]
        prev = Thread.current[:lyn_current_user]
        prev_scoped = Thread.current[:lyn_user_scoped]
        Thread.current[:lyn_user_scoped] = true
        Thread.current[:lyn_current_user_set] = true
        Thread.current[:lyn_current_user] = user
        clear_cache!
        yield
      ensure
        Thread.current[:lyn_user_scoped] = prev_scoped
        Thread.current[:lyn_current_user_set] = prev_set
        Thread.current[:lyn_current_user] = prev
        clear_cache!
      end

      # Whether the signed-in user passes `auth` (no ability) or `auth "ability"`
      def passes?(ability = nil)
        user = current_user
        !user.nil? && allowed?(user, ability)
      end

      # Signs the user in for the rest of the request. Outside a request (a startup file, a Rack middleware before Lyn)
      # it has no effect on requests in production: there, use with_user around the call to the app.
      def login(user)
        Thread.current[:lyn_user_scoped] = nil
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

      # PBKDF2-HMAC-SHA256 password hashing (stdlib OpenSSL). 600,000 iterations is OWASP's figure for
      # PBKDF2-SHA256; hashes made with fewer still verify, and needs_rehash? says when to replace them.
      PASSWORD_ITERATIONS = 600_000
      # A stored hash names its own iteration count; outside these bounds it is refused rather than run (a hash
      # planted with 2**31 iterations would hang the login; one with 1 iteration is no hash at all)
      MIN_ITERATIONS = 10_000
      MAX_ITERATIONS = 10_000_000

      def hash_password(password, iterations: PASSWORD_ITERATIONS)
        salt = SecureRandom.hex(16)
        dk = OpenSSL::KDF.pbkdf2_hmac(password.to_s, salt: salt, iterations: iterations, length: 32, hash: "sha256")
        "pbkdf2$#{iterations}$#{salt}$#{dk.unpack1('H*')}"
      end

      def verify_password(password, stored)
        parts = stored.to_s.split("$")
        return false unless parts.length == 4 && parts[0] == "pbkdf2" && parts[1].match?(/\A\d{1,9}\z/)
        iterations = parts[1].to_i
        return false unless iterations.between?(MIN_ITERATIONS, MAX_ITERATIONS)
        salt = parts[2]
        expected_hex = parts[3]
        dk = OpenSSL::KDF.pbkdf2_hmac(password.to_s, salt: salt, iterations: iterations, length: 32, hash: "sha256")
        secure_compare(dk.unpack1("H*"), expected_hex)
      rescue StandardError
        false
      end

      # Whether a stored hash was made with weaker settings than hash_password uses now: after a successful
      # login, store hash_password(password) in its place.
      def needs_rehash?(stored)
        parts = stored.to_s.split("$")
        !(parts.length == 4 && parts[0] == "pbkdf2" && parts[1].to_i >= PASSWORD_ITERATIONS)
      end

      # A hash to verify against when there is no account, so "no such user" takes as long as "wrong password"
      # (a faster answer would tell an attacker which emails have accounts)
      def dummy_password_hash
        @dummy_password_hash ||= hash_password(SecureRandom.hex(16))
      end

      # URL-safe base64 without padding. Written with pack, because the base64 library stopped being part of Ruby
      # in 3.4: requiring it would make the gem fail to load unless the app had installed it.
      def base64url(bytes)
        [bytes].pack("m0").tr("+/", "-_").delete("=")
      end
      private :base64url

      # The bytes of a base64url text. Raises ArgumentError when it isn't valid.
      def base64url_decode(text)
        padded = text.tr("-_", "+/")
        (padded + "=" * (-padded.length % 4)).unpack1("m0")
      end
      private :base64url_decode

      # Signed token: HMAC-SHA256 over the payload, which carries an expiry (_exp), a purpose (_pur) and an id
      # (_jti). verify_token accepts it only for the purpose it was made for, so a password-reset or OAuth-state
      # token is not a session cookie, and only until it expires or is revoked.
      def sign_token(payload, purpose:, ttl: 3600)
        raise ArgumentError, "a token needs a purpose" if purpose.to_s.empty?
        data = payload.to_h.transform_keys(&:to_s).merge(
          "_exp" => Time.now.to_i + ttl.to_i, "_pur" => purpose.to_s, "_jti" => SecureRandom.hex(12)
        )
        b64 = base64url(JSON.generate(data))
        "#{b64}.#{OpenSSL::HMAC.hexdigest('SHA256', secret, b64)}"
      end

      # The payload of a token sign_token made for this purpose (without _pur and _jti), or nil
      def verify_token(token, purpose:)
        parsed = token_claims(token)
        return nil unless parsed
        return nil unless parsed["_pur"].is_a?(String) && secure_compare(parsed["_pur"], purpose.to_s)
        return nil if token_revoked?(parsed["_jti"])
        parsed.delete("_pur")
        parsed.delete("_jti")
        parsed
      end

      # Signed session token (purpose "session"), as the session middleware reads it
      def encode_session(payload, ttl: 86_400, purpose: "session")
        sign_token(payload, purpose: purpose, ttl: ttl)
      end

      def decode_session(token, purpose: "session")
        verify_token(token, purpose: purpose)
      end

      # Logs a token out on the server: it stops verifying until it would have expired anyway. Revocations are
      # kept in Lyn::Cache, so use a shared store (FileStore, RedisStore) when several processes serve the app.
      def revoke_token(token)
        parsed = token_claims(token)
        return false unless parsed && parsed["_jti"].is_a?(String)
        ttl = [parsed["_exp"].to_i - Time.now.to_i, 1].max
        Lyn::Cache.put("lyn:revoked:#{parsed['_jti']}", true, ttl: ttl)
        true
      end
      alias revoke_session revoke_token

      def token_revoked?(jti)
        return false unless jti.is_a?(String) && defined?(Lyn::Cache)
        Lyn::Cache.get("lyn:revoked:#{jti}") == true
      rescue StandardError
        true
      end
      private :token_revoked?

      # Signature-checked, unexpired claims of a token, or nil
      def token_claims(token)
        b64, sig = token.to_s.split(".", 2)
        return nil if b64.nil? || sig.nil? || b64.empty? || sig.empty?
        expected = OpenSSL::HMAC.hexdigest("SHA256", secret, b64)
        return nil unless secure_compare(sig, expected)
        parsed = JSON.parse(base64url_decode(b64))
        return nil unless parsed.is_a?(Hash)
        return nil if !parsed["_exp"].is_a?(Integer) || Time.now.to_i > parsed["_exp"]
        parsed
      rescue StandardError
        nil
      end
      private :token_claims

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
        challenge = base64url(OpenSSL::Digest::SHA256.digest(verifier))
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
