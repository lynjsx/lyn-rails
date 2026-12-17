# server.rb — starts the app with sessions turned on (docs/auth-and-middleware.md, Step 2)
require "lyn_rails"

config = Lyn::Config.load_file(__dir__)
config.hot_reload = ENV["HOT"] != "0" && !Lyn::Auth.production?
config.login_path = "/login"

app = Lyn::Http::App.new(Lyn::Project.new(config))
app.use(Lyn::Auth.session_middleware(cookie_name: "lyn_session"))

Lyn::Http::DevServer.new(app, host: "127.0.0.1", port: Integer(ENV.fetch("PORT", "9300"))).start
