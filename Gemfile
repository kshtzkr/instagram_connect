source "https://rubygems.org"

# Specify your gem's dependencies in instagram_connect.gemspec.
gemspec

# The gemspec allows every Rails from 7.1 up. CI sets RAILS_VERSION to run the
# suite against each minor in that range; unset, the newest release is used.
rails_version = ENV["RAILS_VERSION"]
gem "rails", "~> #{rails_version}.0" if rails_version
# Active Support before 8.1 passes JSON.generate an option json 3 rejects, so
# those Rails versions do not run on json 3 at all.
gem "json", "< 3" if rails_version && rails_version < "8.1"

gem "puma"

gem "sqlite3"
# The suite runs on SQLite by default so a contributor needs no services, and on
# Postgres in CI so adapter-specific DDL in db/migrate cannot reach an adopter
# unnoticed. See INSTAGRAM_CONNECT_TEST_DATABASE_URL in spec/rails_helper.rb.
gem "pg"
gem "rack-test"
gem "webmock"
# rspec-rails 8 dropped Rails 7.1.
gem "rspec-rails", rails_version == "7.1" ? "~> 7.1" : "~> 8.0"
gem "factory_bot"
gem "simplecov", require: false

# Omakase Ruby styling [https://github.com/rails/rubocop-rails-omakase/]
gem "rubocop-rails-omakase", require: false
