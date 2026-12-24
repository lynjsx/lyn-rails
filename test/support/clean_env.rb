# frozen_string_literal: true

# Gives each test the environment variables it found back: `lynr serve --split=NAME`, an app's .env and the like set
# them for the whole process, and with it for the tests that run next.
module CleanEnv
  def before_setup
    @env_before_test = ENV.to_h
    super
  end

  def after_teardown
    super
  ensure
    ENV.replace(@env_before_test)
  end
end
