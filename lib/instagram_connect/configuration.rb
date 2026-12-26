require "logger"

module InstagramConnect
  # Host-facing configuration, set via InstagramConnect.configure { |c| ... }.
  #
  # +auth_path+ selects which Meta login flow + Graph host the gem talks to:
  #   :instagram_login  -> graph.instagram.com, no Facebook Page required
  #   :facebook_login   -> graph.facebook.com, requires a linked Facebook Page
  #
  # Secrets fall back to ENV so a host can configure entirely through the
  # environment (e.g. container secrets) without an initializer edit.
  class Configuration
    AUTH_PATHS = %i[instagram_login facebook_login].freeze

    # The gem ships a complete, self-styled UI. A host tints it to its brand by
    # overriding any of these via `config.theme = { primary: "#0057a8", ... }` —
    # no CSS or view files needed in the host app.
    DEFAULT_THEME = {
      primary: "#2563eb",
      primary_contrast: "#ffffff",
      bg: "#f7f8fa",
      surface: "#ffffff",
      text: "#111827",
      muted: "#6b7280",
      border: "#e5e7eb",
      radius: "12px",
      font: "Inter, system-ui, -apple-system, Segoe UI, Roboto, sans-serif",
      customer_bubble: "#f1f3f5",
      staff_bubble: "#eef2ff",
      ok: "#16a34a",
      warn: "#d97706",
      err: "#dc2626"
    }.freeze

    attr_accessor :app_id, :app_secret, :verify_token,
                  :graph_version, :redirect_uri, :encrypt_tokens,
                  :parent_controller, :authenticate_with, :current_user_id_resolver,
                  :on_message, :on_comment, :on_postback,
                  :logger, :default_per_page, :inherit_host_layout,
                  :media_max_bytes, :allowed_media_types, :after_connect_redirect,
                  :webhook_max_bytes, :encrypt_webhook_receipts,
                  :webhook_receipt_encryption_options, :webhook_receipt_retention,
                  :require_authentication, :account_scope,
                  :media_proxy, :media_allowed_hosts, :queue_name
    attr_reader :auth_path
    attr_writer :theme

    # A copy of this configuration pinned to one auth path. Accounts store the
    # path they were connected with, and a host can have both — so the global
    # setting is the default for *new* connections, never an override on an
    # existing one.
    def for_auth_path(path)
      return self if path.blank? || path.to_sym == auth_path

      dup.tap { |copy| copy.auth_path = path }
    end

    def initialize
      @auth_path = (ENV["INSTAGRAM_CONNECT_AUTH_PATH"] || "instagram_login").to_sym
      @app_id = ENV["INSTAGRAM_CONNECT_APP_ID"] || ENV["INSTAGRAM_APP_ID"]
      @app_secret = ENV["INSTAGRAM_CONNECT_APP_SECRET"] || ENV["INSTAGRAM_APP_SECRET"]
      @verify_token = ENV["INSTAGRAM_CONNECT_VERIFY_TOKEN"] || ENV["INSTAGRAM_VERIFY_TOKEN"]
      @graph_version = ENV.fetch("INSTAGRAM_CONNECT_GRAPH_VERSION", "v21.0")
      @redirect_uri = ENV["INSTAGRAM_CONNECT_REDIRECT_URI"]
      @encrypt_tokens = true
      @parent_controller = "::ApplicationController"
      @authenticate_with = nil
      # Refuse every engine screen when no authenticate_with hook is set. Off
      # by default: a host may authenticate in its parent controller instead.
      @require_authentication = false
      # Which connected accounts the signed-in operator may use: a callable run
      # in the controller, returning an Account relation. Unset, every operator
      # the host lets in can use every account — set it for multi-account
      # isolation.
      @account_scope = nil
      @current_user_id_resolver = -> { respond_to?(:current_user) && current_user ? current_user.id : nil }
      @on_message = nil
      @on_comment = nil
      @on_postback = nil
      @logger = Logger.new($stdout)
      # The Active Job queue the gem's jobs go on. The host's workers must
      # serve it.
      @queue_name = :default
      @default_per_page = 25
      # Default false: the gem renders in its own self-contained layout (its own
      # chrome + styles), like an admin engine. Set true to render inside the
      # host's application layout instead (then include the gem styles in your
      # <head> via `instagram_connect_styles`).
      @inherit_host_layout = false
      @theme = {}
      # Where the OAuth callback redirects after connecting an account.
      @after_connect_redirect = "/"
      # The largest webhook body the endpoint will read. Meta batches at most
      # 1000 small events, so this is far above anything genuine.
      @webhook_max_bytes = 10 * 1024 * 1024
      # Stored webhooks awaiting ingest. nil encrypts them whenever the host has
      # Active Record Encryption configured; true requires it; false turns it
      # off. Independent of encrypt_tokens. See ReceiptEncryption.
      @encrypt_webhook_receipts = nil
      @webhook_receipt_encryption_options = {}
      # How long a webhook that could not be ingested is kept, message text
      # included, before it is purged. In seconds; nil keeps it for ever.
      @webhook_receipt_retention = 30 * 24 * 60 * 60
      @media_max_bytes = 25 * 1024 * 1024
      # Inbound media is fetched directly, never through a proxy named in the
      # environment. A host that must egress through one names it here.
      @media_proxy = nil
      # Host names (and their subdomains) media may be downloaded from. Empty
      # means no such restriction; the network-level guard in Media::SafeFetch
      # applies either way.
      @media_allowed_hosts = []
      @allowed_media_types = %w[
        image/jpeg image/png image/gif image/webp
        video/mp4 audio/mpeg audio/aac application/pdf
      ].freeze
    end

    # Coerce to a symbol so hosts may pass a string ("facebook_login") from a
    # config hash or ENV.
    def auth_path=(value)
      @auth_path = value&.to_sym
    end

    # The host's theme overrides merged over the gem defaults.
    def resolved_theme
      DEFAULT_THEME.merge(@theme || {})
    end

    # Called by .configure at boot. Validates only structural config (a known
    # auth_path) so an unconfigured host can still boot; secret presence is
    # enforced lazily at the point of use (Client / OAuth).
    def validate!
      unless AUTH_PATHS.include?(auth_path)
        raise ConfigurationError,
          "auth_path must be one of #{AUTH_PATHS.join(', ')} (got #{auth_path.inspect})"
      end
      true
    end
  end
end
