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
    # The limit for finding one person among the accounts: "the first 200" don't have everybody
    EVERYONE = 1_000_000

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
        # (APP_KEY: the random key `lynr new` writes to .env)
        env_secret = ENV["LYN_APP_SECRET"].to_s
        env_secret = ENV["APP_KEY"].to_s if env_secret.empty?
        unless env_secret.empty?
          check_secret_strength!(env_secret)
          return @secret = env_secret
        end
        if production?
          raise Lyn::Error, "LYN_APP_SECRET is not set: set it (or Lyn::Auth.secret) to a long random value"
        end
        unless @warned_secret
          @warned_secret = true
          warn "[lyn-ruby] LYN_APP_SECRET is not set: signing sessions with a random key until this process exits"
        end
        @secret = SecureRandom.hex(32)
      end

      # Whether there is a key to sign sessions with
      def secret?
        [@secret, ENV["LYN_APP_SECRET"], ENV["APP_KEY"]].any? { |value| !value.to_s.empty? }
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

      SESSION_TTL = 14 * 24 * 3600

      # The cookie login() writes and every request reads (no middleware needed)
      def session_cookie_name
        @session_cookie_name || "lyn_session"
      end
      attr_writer :session_cookie_name

      # Signs the user in for the rest of the request and, inside a request, for the next ones too: the response
      # carries a signed session cookie (remember: its lifetime in seconds). Outside a request (a startup file, a
      # Rack middleware before Lyn) it has no effect on requests in production: there, use with_user.
      def login(user, remember: SESSION_TTL)
        user = public_user(user)
        Thread.current[:lyn_user_scoped] = nil
        Thread.current[:lyn_current_user_set] = true
        Thread.current[:lyn_current_user] = user
        if (jar = Thread.current[:lyn_response_cookies])
          token = encode_session(session_payload(user), ttl: remember)
          jar << session_cookie(token, remember)
        end
        clear_cache!
        user
      end

      # Signs out: for the rest of the request, and (inside a request) revokes the session cookie and clears it
      def logout
        Thread.current[:lyn_current_user_set] = nil
        Thread.current[:lyn_current_user] = nil
        if (jar = Thread.current[:lyn_response_cookies])
          req = Thread.current[:lyn_http_request]
          old = req && req.cookies[session_cookie_name]
          revoke_token(old) if old && !old.empty?
          jar << session_cookie("", 0)
        end
        clear_cache!
        nil
      end

      # Checks credentials against the users table (or users_provider) and signs the user in. Every key but
      # "password" picks the account: attempt("email" => e, "password" => pw). The user (without its password
      # hash), or nil. A wrong email takes as long as a wrong password, and an old hash is upgraded on success.
      def attempt(credentials = nil, remember: SESSION_TTL, **fields)
        creds = (credentials || {}).to_h.merge(fields).transform_keys(&:to_s)
        password = creds.delete("password").to_s
        return nil if creds.empty? || password.empty?
        row = find_account(creds)
        stored = row && (row[password_column] || row["password_hash"] || row["password"])
        ok = verify_password(password, stored || dummy_password_hash)
        return nil unless ok && row && stored
        rehash!(row, password) if needs_rehash?(stored)
        login(row, remember: remember)
      end

      # The user a session cookie (or an Authorization: Bearer token from issue_token) names, or nil
      def user_from_request(req)
        if (bearer = req.header("authorization").to_s[/\ABearer\s+(\S+)\z/i, 1])
          data = verify_token(bearer, purpose: "token:access")
          return data && resolve_session(data)
        end
        token = req.cookies[session_cookie_name]
        return nil if token.nil? || token.empty?
        data = decode_session(token)
        data && resolve_session(data)
      end

      # A signed token for an API client: `Authorization: Bearer <token>` signs it in on every request.
      # type and audience must match when it is verified (verify_token(t, purpose: "token:access", audience: ...)).
      def issue_token(user, type: "access", audience: nil, ttl: 3600)
        sign_token(session_payload(public_user(user)), purpose: "token:#{type}", ttl: ttl, audience: audience)
      end

      # A user hash without its password columns
      def public_user(user)
        return user unless user.is_a?(Hash)
        user.reject { |k, _| [password_column, "password", "password_hash"].include?(k.to_s) }
      end

      # A user (its keys are texts) with "id" too, where the app calls that column something else: Studio's page looks for
      # it by that name
      def with_id(user)
        user.empty? || user.key?("id") ? user : { "id" => user[id_column.to_s] || "?" }.merge(user)
      end

      def check?
        !current_user.nil?
      end

      def clear_cache!
        Lyn::Permissions.clear_cache! if defined?(Lyn::Permissions)
      end

      def reset!
        @gates = {}
        @session_cookie_name = nil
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

      # --- Impersonation (Lyn Studio, development only) --------------------------------------------------------------
      #
      # Studio's "Sign in as" writes a signed cookie naming the account; while it is there (and Studio is on: never in
      # production) the app's requests run as that account. The cookie is signed with the app's secret for this purpose
      # only, so it can't be made or reused as a session.

      IMPERSONATE_COOKIE = "lyn_impersonate"
      IMPERSONATE_TTL = 8 * 3600

      # The cookie that makes later requests run as user (by: the real user's id, or nil)
      def impersonation_cookie(user, by: nil)
        payload = session_payload(public_user(user)).merge("by" => by)
        token = encode_session(payload, ttl: IMPERSONATE_TTL, purpose: "studio:impersonate")
        "#{IMPERSONATE_COOKIE}=#{token}; Path=/; HttpOnly; SameSite=Lax; Max-Age=#{IMPERSONATE_TTL}"
      end

      def stop_impersonation_cookie
        "#{IMPERSONATE_COOKIE}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0"
      end

      # {user:, by:} when req carries a valid impersonation cookie, else nil. Callers check that Studio is on.
      def impersonation(req)
        return nil if production?
        token = req.cookies[IMPERSONATE_COOKIE]
        return nil if token.nil? || token.empty?
        data = decode_session(token, purpose: "studio:impersonate")
        return nil unless data.is_a?(Hash)
        by = data["by"]
        user = resolve_session(data.reject { |k, _| k == "by" })
        user ? { user: user, by: by } : nil
      rescue StandardError
        nil
      end

      # The account Studio signed in as for this request, in place of the user the app found (signed_in), or signed_in
      # when there is none. An app whose auth_resolver returns objects of its own gets one of them: what
      # config.impersonation_resolver makes of the account, else a record of the same class (ActiveRecord's find_by).
      def impersonated(req, signed_in, config)
        return signed_in unless config.studio_enabled? && (info = impersonation(req))
        mark_impersonation(info)
        account = info[:user]
        if config.impersonation_resolver
          config.impersonation_resolver.call(account)
        elsif signed_in && !signed_in.is_a?(Hash) && signed_in.class.respond_to?(:find_by)
          signed_in.class.find_by(id_column => account[id_column.to_s] || account["id"])
        else
          account
        end
      end

      # The account with this id or email, without its password, or nil
      def account(id: "", email: "")
        id = id.to_s
        if @users_provider.nil? && users_table?
          rows = Lyn::Db.table(table_name)
          row = rows.where(id_column, id).first unless id.empty?
          row ||= rows.where("email", email).first if !email.empty? && Lyn::Db.columns(table_name).include?("email")
          return public_user(row) if row && (id.empty? || row[id_column.to_s].to_s == id)
        end
        impersonatable_accounts(EVERYONE).find do |acc|
          (!id.empty? && (acc.key?(id_column.to_s) ? acc[id_column.to_s] : acc["id"]).to_s == id) ||
            (id.empty? && !email.empty? && acc["email"].to_s.casecmp?(email))
        end
      end

      # Whether this request runs as an impersonated account (set by the app as it reads the request)
      def impersonating?
        !!Thread.current[:lyn_impersonating]
      end

      def mark_impersonation(info)
        Thread.current[:lyn_impersonating] = !info.nil?
      end

      # Whether users_provider can list users. An object with only find_by_credentials serves Lyn::Auth.attempt; the
      # Studio and the Admin Console, which look an account up again by its id, can't use it
      def lists_users?
        @users_provider.respond_to?(:call)
      end

      # What the app's users_provider lists: ->(limit) { [{ "id" => 1, ... }] }, or a lambda without the limit
      def provided_users(limit)
        return [] unless lists_users?
        everyone = @users_provider.respond_to?(:arity) && @users_provider.arity.zero?
        Array(everyone ? @users_provider.call : @users_provider.call(limit))
      end

      # Lists accounts from DB users table or configured users_provider (excluding password hashes). roles: only accounts
      # with one of these (in small letters)
      def impersonatable_accounts(limit = 50, roles: nil)
        rows = if roles
                 accounts_with_roles(roles, limit)
               elsif @users_provider
                 provided_users(limit)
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

      # (asked for by role: behind a thousand customers the administrator isn't among the first fifty accounts)
      def accounts_with_roles(roles, limit)
        if @users_provider
          return provided_users(EVERYONE).select { |row| row.is_a?(Hash) && roles.include?((row["role"] || row[:role]).to_s.strip.downcase) }.first(limit)
        end
        return [] unless users_table? && Lyn::Db.columns(table_name).include?("role")
        conn = Lyn::Db.connection
        conn.query("SELECT * FROM #{conn.quote_ident(table_name)} WHERE LOWER(TRIM(#{conn.quote_ident("role")})) IN (#{(["?"] * roles.length).join(", ")}) " \
                   "ORDER BY #{conn.quote_ident(id_column)} LIMIT #{limit.to_i}", roles)
      end
      private :accounts_with_roles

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

      # Signed token: HMAC-SHA256 over the payload, which carries an expiry (_exp), a purpose (_pur), an id (_jti)
      # and, if given, an audience (_aud). verify_token accepts it only for the purpose (and audience) it was made
      # for, so a password-reset or OAuth-state token is not a session cookie, and only until it expires or is revoked.
      def sign_token(payload, purpose:, ttl: 3600, audience: nil)
        raise ArgumentError, "a token needs a purpose" if purpose.to_s.empty?
        data = payload.to_h.transform_keys(&:to_s).merge(
          "_exp" => Time.now.to_i + ttl.to_i, "_pur" => purpose.to_s, "_jti" => SecureRandom.hex(12)
        )
        data["_aud"] = audience.to_s unless audience.nil?
        b64 = base64url(JSON.generate(data))
        "#{b64}.#{OpenSSL::HMAC.hexdigest('SHA256', secret, b64)}"
      end

      # The payload of a token sign_token made for this purpose (without _pur, _jti and _aud), or nil.
      # audience: the token must have been made for it (a token made for one is refused without it).
      # leeway: seconds a token is still accepted after it expired (clocks of several servers differ).
      def verify_token(token, purpose:, audience: nil, leeway: 0)
        parsed = token_claims(token, leeway: leeway)
        return nil unless parsed
        return nil unless parsed["_pur"].is_a?(String) && secure_compare(parsed["_pur"], purpose.to_s)
        aud = parsed.delete("_aud")
        return nil unless aud.nil? ? audience.nil? : (!audience.nil? && secure_compare(aud.to_s, audience.to_s))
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
        store = Lyn::Cache.store
        store.public_send(store.respond_to?(:get!) ? :get! : :get, "lyn:revoked:#{jti}") == true
      rescue StandardError
        true # (the list can't be read: nobody gets in with a token that may be on it)
      end
      private :token_revoked?

      # Signature-checked, unexpired claims of a token, or nil
      def token_claims(token, leeway: 0)
        b64, sig = token.to_s.split(".", 2)
        return nil if b64.nil? || sig.nil? || b64.empty? || sig.empty?
        expected = OpenSSL::HMAC.hexdigest("SHA256", secret, b64)
        return nil unless secure_compare(sig, expected)
        parsed = JSON.parse(base64url_decode(b64))
        return nil unless parsed.is_a?(Hash)
        return nil if !parsed["_exp"].is_a?(Integer) || Time.now.to_i > parsed["_exp"] + leeway.to_i.clamp(0, 3600)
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

      # Session-cookie middleware that hydrates `req.user` automatically. The app reads the login() cookie on its
      # own; this is for a cookie of another name.
      def session_middleware(cookie_name: "lyn_session")
        lambda do |req, next_fn|
          cookie_hdr = req.header("cookie").to_s
          if (m = cookie_hdr.match(/(?:^|;\s*)#{Regexp.escape(cookie_name)}=([^;]+)/))
            data = decode_session(m[1])
            req.user = resolve_session(data) if data
          end
          next_fn.call(req)
        end
      end

      private

      # What a session token keeps: the user's id when the users table can load it again (so a deleted or changed
      # account is seen on the next request), else the user hash itself (no password columns)
      def session_payload(user)
        id = read_attr(user, id_column)
        # (A database that can't answer is an error here: the session would keep the account as it is now, also when it is
        # deleted later. Accounts that users_provider lists aren't looked up in the table: see resolve_session)
        if !id.nil? && users_provider.nil? && Lyn::Db.connected? && Lyn::Db.connection.table_there?(table_name) && users_row?(user, id)
          { "_uid" => id }
        else
          { "_user" => user.is_a?(Hash) ? user : { id_column => id } }
        end
      end

      # Whether user is a row of the users table, not somebody who merely has the id of one: account 7 of GitHub isn't
      # user 7. The id has the column's type, a Hash has no other keys than the columns, and the address is the row's.
      def users_row?(user, id)
        row = Lyn::Db.table(table_name).where(id_column, id).first
        return false if row.nil? || row[id_column].class != id.class
        return true unless user.is_a?(Hash)
        given = user.transform_keys(&:to_s)
        (given.keys - row.keys).empty? && (!given.key?("email") || given["email"] == row["email"])
      end

      def resolve_session(data)
        if data.key?("_uid")
          row = users_provider ? nil : session_row(data["_uid"])
          row ? public_user(row) : nil
        elsif data.key?("_user")
          data["_user"]
        else
          data # a token the app made itself with encode_session
        end
      end

      # The account of a session, with one query: only when that fails is the table looked for
      def session_row(id)
        Lyn::Db.table(table_name).where(id_column, id).first if Lyn::Db.connected?
      rescue StandardError
        raise if users_table?
        nil
      end

      def users_table?
        Lyn::Db.connected? && Lyn::Db.connection.table_there?(table_name)
      rescue StandardError => e
        Lyn::Db.out_of_reach(e)
        false
      end

      def find_account(creds)
        if @users_provider && @users_provider.respond_to?(:find_by_credentials)
          return @users_provider.find_by_credentials(creds)
        end
        return nil unless users_table?
        cols = Lyn::Db.columns(table_name).map(&:downcase)
        q = Lyn::Db.table(table_name)
        creds.each do |k, v|
          return nil unless cols.include?(k.downcase) && (v.is_a?(String) || v.is_a?(Integer))
          q = q.where(k, v)
        end
        q.first
      end

      def rehash!(row, password)
        return unless users_table? && row[id_column]
        col = row.key?(password_column) ? password_column : (row.key?("password_hash") ? "password_hash" : "password")
        Lyn::Db.table(table_name).where(id_column, row[id_column]).update(col => hash_password(password))
      rescue StandardError
        nil
      end

      def session_cookie(value, max_age)
        req = Thread.current[:lyn_http_request]
        secure = req.respond_to?(:https?) && req.https? ? "; Secure" : ""
        "#{session_cookie_name}=#{value}; Path=/; HttpOnly; SameSite=Lax; Max-Age=#{max_age.to_i}#{secure}"
      end
    end
  end
end
require_relative "auth/oauth"
