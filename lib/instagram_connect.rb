require "logger"
require_relative "instagram_connect/version"
require_relative "instagram_connect/errors"
require_relative "instagram_connect/usage"
require_relative "instagram_connect/result"
require_relative "instagram_connect/configuration"
require_relative "instagram_connect/auth/strategy"
require_relative "instagram_connect/auth/instagram_login"
require_relative "instagram_connect/auth/facebook_login"
require_relative "instagram_connect/auth"
require_relative "instagram_connect/client"
require_relative "instagram_connect/connect"
require_relative "instagram_connect/signature_verifier"
require_relative "instagram_connect/media/limits"
require_relative "instagram_connect/media/attaching"
require_relative "instagram_connect/media/safe_fetch"
require_relative "instagram_connect/text_splitter"
require_relative "instagram_connect/messaging_window"
require_relative "instagram_connect/ingest"
require_relative "instagram_connect/rate_limiter"
require_relative "instagram_connect/receipt_encryption"
require_relative "instagram_connect/doctor"

# InstagramConnect connects a Rails app to Instagram over the official Meta
# Graph API: receive and reply to DMs and comments in real time via
# HMAC-verified webhooks, publish posts, and manage OAuth tokens.
#
#   InstagramConnect.configure do |c|
#     c.auth_path   = :facebook_login
#     c.app_id      = Rails.application.credentials.dig(:instagram_connect, :app_id)
#     c.app_secret  = Rails.application.credentials.dig(:instagram_connect, :app_secret)
#     c.verify_token = Rails.application.credentials.dig(:instagram_connect, :verify_token)
#   end
module InstagramConnect
  # Every table the gem's migrations own, in dependency order (parents first).
  # Hosts use it to audit what the engine added to their schema; the suite uses
  # it to assert the migrations actually built what the models expect.
  TABLES = %w[
    instagram_connect_accounts
    instagram_connect_conversations
    instagram_connect_messages
    instagram_connect_inbound_messages
    instagram_connect_comments
    instagram_connect_webhook_events
    instagram_connect_message_reactions
    instagram_connect_message_attachments
    instagram_connect_media
    instagram_connect_mentions
    instagram_connect_insight_snapshots
    instagram_connect_api_budgets
    instagram_connect_webhook_receipts
    instagram_connect_message_sends
  ].freeze

  class << self
    def configuration
      @configuration ||= Configuration.new
    end

    attr_writer :configuration

    def configure
      yield(configuration)
      configuration.validate!
      configuration
    end

    def reset!
      @configuration = Configuration.new
    end

    # What is waiting on the recovery jobs, for a host's own monitoring. The
    # gem schedules nothing, so a number that keeps growing here means
    # ReplayEventsJob is not being run.
    def recovery_status
      overdue = WebhookReceipt.overdue
      {
        overdue_receipts: overdue.count,
        oldest_overdue_receipt_at: overdue.minimum(:received_at),
        dead_receipts: WebhookReceipt.dead.count,
        failed_events: WebhookEvent.where(status: "failed").count,
        stale_sends: Message.stale_sending.count
      }
    end

    # The gem's base stylesheet, inlined into its layout so the UI is styled
    # with no host asset-pipeline setup required.
    def base_css
      @base_css ||= File.read(
        File.expand_path("../app/assets/stylesheets/instagram_connect/application.css", __dir__)
      )
    end
  end
end

# Both markers: SimpleCov before 1.0 (what Ruby 3.1 resolves) knows only the
# second.
# simplecov:disable
# :nocov:
if defined?(Rails::Engine)
  require_relative "instagram_connect/engine"
elsif defined?(Rails::Railtie)
  require_relative "instagram_connect/railtie"
end
# :nocov:
# simplecov:enable
