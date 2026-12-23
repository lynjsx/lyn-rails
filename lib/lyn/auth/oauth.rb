# frozen_string_literal: true

require "net/http"
require "uri"
require "json"
require "securerandom"

module Lyn
  module Auth
    # OAuth 2.0 / OpenID Connect sign-in with provider presets, a signed state cookie, PKCE, the code exchange and the
    # user fetch. Standard library only (Net::HTTP).
    #
    #   Lyn::Auth::OAuth.provider(:github, client_id: ENV["GITHUB_ID"], client_secret: ENV["GITHUB_SECRET"],
    #                             redirect_uri: "https://app.example/auth/github/callback")
    #   OAuth.redirect(:github)              # a Response to the provider, with the state cookie
    #   profile = OAuth.callback(:github, req) # {"provider", "id", "email", "name", "avatar", "raw"}
    #
    # "email" is an address the provider verified, else nil; one it gave without verifying is "unverified_email": fine
    # to show or prefill, never to find an account by.
    module OAuth
      class Error < Lyn::Error; end

      PRESETS = {
        github: {
          authorize_url: "https://github.com/login/oauth/authorize",
          token_url: "https://github.com/login/oauth/access_token",
          user_url: "https://api.github.com/user",
          emails_url: "https://api.github.com/user/emails",
          scope: "read:user user:email",
          map: ->(u) { { "id" => u["id"], "email" => u["email"], "name" => u["name"] || u["login"], "avatar" => u["avatar_url"] } }
        },
        google: {
          authorize_url: "https://accounts.google.com/o/oauth2/v2/auth",
          token_url: "https://oauth2.googleapis.com/token",
          user_url: "https://openidconnect.googleapis.com/v1/userinfo",
          scope: "openid email profile",
          map: ->(u) { { "id" => u["sub"], **address(u["email"], u["email_verified"]), "name" => u["name"], "avatar" => u["picture"] } }
        },
        discord: {
          authorize_url: "https://discord.com/oauth2/authorize",
          token_url: "https://discord.com/api/oauth2/token",
          user_url: "https://discord.com/api/users/@me",
          scope: "identify email",
          map: lambda { |u|
            avatar = u["avatar"] && "https://cdn.discordapp.com/avatars/#{u['id']}/#{u['avatar']}.png"
            { "id" => u["id"], **address(u["email"], u["verified"]), "name" => u["global_name"] || u["username"], "avatar" => avatar }
          }
        },
        microsoft: {
          authorize_url: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
          token_url: "https://login.microsoftonline.com/common/oauth2/v2.0/token",
          user_url: "https://graph.microsoft.com/oidc/userinfo",
          scope: "openid email profile",
          # Microsoft doesn't say whether somebody confirmed the address: a tenant's administrator types it in
          map: ->(u) { { "id" => u["sub"], **address(u["email"], false), "name" => u["name"], "avatar" => nil } }
        }
      }.freeze

      STATE_COOKIE = "lyn_oauth"
      STATE_TTL = 600

      class << self
        # name: a preset (:github, :google, :discord, :microsoft) or any name with authorize_url:, token_url:,
        # user_url: (an OpenID Connect provider: its userinfo endpoint) and optionally map: ->(raw) { {...} }
        def provider(name, client_id:, client_secret:, redirect_uri:, scope: nil, **custom)
          base = PRESETS[name.to_sym] || {}
          conf = base.merge(custom).merge(client_id: client_id, client_secret: client_secret, redirect_uri: redirect_uri)
          conf[:scope] = scope if scope
          conf[:map] ||= ->(u) { { "id" => u["sub"] || u["id"], **address(u["email"], u["email_verified"]), "name" => u["name"], "avatar" => u["picture"] } }
          %i[authorize_url token_url user_url].each do |k|
            raise ArgumentError, "OAuth provider #{name}: #{k} is needed" if conf[k].to_s.empty?
          end
          providers[name.to_sym] = conf
        end

        def providers
          @providers ||= {}
        end

        def reset!
          @providers = {}
          @http = nil
        end

        # How requests are made: ->(method, url, headers, body) { [status, body_string] }. Tests replace it.
        attr_writer :http

        # The provider's sign-in page, as a redirect that also sets the signed state cookie (state + PKCE verifier)
        def redirect(name, req: Thread.current[:lyn_http_request])
          conf = config_for(name)
          pkce = Lyn::Auth.pkce_pair
          state = SecureRandom.hex(16)
          url = Lyn::Auth.oauth_authorize_url(endpoint: conf[:authorize_url], client_id: conf[:client_id],
                                              redirect_uri: conf[:redirect_uri], scope: conf[:scope], state: state,
                                              code_challenge: pkce[:challenge])
          token = Lyn::Auth.sign_token({ "p" => name.to_s, "s" => state, "v" => pkce[:verifier] },
                                       purpose: "oauth-state", ttl: STATE_TTL)
          Lyn::Http::Response.redirect(url, allow_external: true, headers: { "set-cookie" => state_cookie(token, STATE_TTL, req) })
        end

        # Checks the state, exchanges the code and fetches the user. Raises OAuth::Error when anything is off
        # (a state that doesn't match: a forged callback). Clear the state cookie with clear_state_cookie.
        def callback(name, req)
          conf = config_for(name)
          if (err = req.query["error"])
            raise Error, "The provider refused the sign-in: #{err.to_s[0, 100]}"
          end
          saved = Lyn::Auth.verify_token(req.cookies[STATE_COOKIE].to_s, purpose: "oauth-state")
          state = req.query["state"].to_s
          unless saved && saved["p"] == name.to_s && !state.empty? && Lyn::Auth.secure_compare(saved["s"].to_s, state)
            raise Error, "OAuth state doesn't match: start the sign-in again"
          end
          code = req.query["code"].to_s
          raise Error, "No authorization code in the callback" if code.empty?

          status, body = http.call("POST", conf[:token_url], { "accept" => "application/json",
                                                              "content-type" => "application/x-www-form-urlencoded" },
                                   URI.encode_www_form("grant_type" => "authorization_code", "code" => code,
                                                       "redirect_uri" => conf[:redirect_uri], "client_id" => conf[:client_id],
                                                       "client_secret" => conf[:client_secret], "code_verifier" => saved["v"]))
          tokens = parse_json(body)
          access = tokens["access_token"].to_s
          raise Error, "The token exchange failed (HTTP #{status})" if status.to_i >= 400 || access.empty?

          auth = { "authorization" => "Bearer #{access}", "accept" => "application/json", "user-agent" => "lyn-ruby" }
          status, body = http.call("GET", conf[:user_url], auth, nil)
          raise Error, "Fetching the user failed (HTTP #{status})" if status.to_i >= 400
          raw = parse_json(body)
          profile = conf[:map].call(raw).transform_keys(&:to_s)
          # Everyone without an id would share one account
          id = profile["id"]
          unless (id.is_a?(String) && !id.strip.empty?) || id.is_a?(Integer)
            raise Error, "The provider's answer has no id for this user, so the sign-in was refused"
          end
          if profile["email"].nil? && conf[:emails_url]
            _s, list = http.call("GET", conf[:emails_url], auth, nil)
            emails = JSON.parse(list.to_s) rescue [] # rubocop:disable Style/RescueModifier
            primary = Array(emails).find { |e| e.is_a?(Hash) && e["primary"] && e["verified"] }
            profile["email"] = primary && primary["email"]
          end
          profile.merge("provider" => name.to_s, "id" => profile["id"]&.to_s, "raw" => raw, "access_token" => access)
        end

        # A set-cookie value that deletes the state cookie: put it on the callback's response
        def clear_state_cookie(req = Thread.current[:lyn_http_request])
          state_cookie("", 0, req)
        end

        private

        # An address counts only when the provider says that it checked it
        def address(email, verified)
          return { "email" => email, "unverified_email" => nil } if verified.to_s == "true"
          { "email" => nil, "unverified_email" => email }
        end

        def config_for(name)
          providers[name.to_sym] or raise Error, "OAuth provider #{name} is not configured (Lyn::Auth::OAuth.provider)"
        end

        def state_cookie(value, max_age, req)
          secure = req.respond_to?(:https?) && req.https? ? "; Secure" : ""
          # Lax: the provider's redirect back is a top-level GET, which still carries it
          "#{STATE_COOKIE}=#{value}; Path=/; HttpOnly; SameSite=Lax; Max-Age=#{max_age}#{secure}"
        end

        def parse_json(body)
          data = JSON.parse(body.to_s)
          data.is_a?(Hash) ? data : {}
        rescue JSON::ParserError
          # GitHub without Accept: application/json answers a form-encoded body
          URI.decode_www_form(body.to_s).to_h
        end

        def http
          @http ||= lambda do |method, url, headers, body|
            uri = URI(url)
            Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 10) do |h|
              req = method == "POST" ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
              headers.each { |k, v| req[k] = v }
              req.body = body if body
              res = h.request(req)
              [res.code.to_i, res.body.to_s]
            end
          end
        end
      end
    end
  end
end
