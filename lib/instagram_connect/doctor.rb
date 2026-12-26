module InstagramConnect
  # Preflight configuration checks, surfaced by the `instagram_connect doctor`
  # CLI. Returns a list of { label:, ok: } so the CLI (or a host) can render it.
  class Doctor
    RECEIPT_ENCRYPTION = {
      encrypted: "webhook receipts are encrypted at rest",
      off: "webhook receipts are stored unencrypted (encrypt_webhook_receipts is false)",
      unavailable: "webhook receipts are stored unencrypted: Active Record Encryption is not configured",
      required_but_unavailable: "encrypt_webhook_receipts is required but no key is available: " \
                                "webhooks are refused until one is configured"
    }.freeze

    def self.run(config: InstagramConnect.configuration)
      [
        check("auth_path is valid", Configuration::AUTH_PATHS.include?(config.auth_path)),
        check("app_id is set", present?(config.app_id)),
        check("app_secret is set", present?(config.app_secret)),
        check("verify_token is set", present?(config.verify_token))
      ]
    end

    # What a production install should read before going live. Kept apart from
    # .run: those checks stop the gem working at all, these describe choices a
    # host may have made on purpose. The first two need only the configuration;
    # the rest need a booted application and its database.
    def self.production(config: InstagramConnect.configuration)
      [
        check("authenticate_with is set (expected unset only when the parent controller authenticates)",
              config.authenticate_with.respond_to?(:call)),
        check("account_scope is set (without it every signed-in operator can use every connected account)",
              config.account_scope.respond_to?(:call))
      ] + runtime(config)
    end

    def self.runtime(config)
      encryption = ReceiptEncryption.status(config)
      waiting = InstagramConnect.recovery_status
      [
        check(RECEIPT_ENCRYPTION.fetch(encryption), encryption == :encrypted),
        check("no webhook receipts are overdue or dead (#{waiting[:overdue_receipts]} overdue, " \
              "#{waiting[:dead_receipts]} dead): ReplayEventsJob is being run",
              waiting[:overdue_receipts].zero? && waiting[:dead_receipts].zero?)
      ]
    rescue StandardError => e
      [ check("runtime checks need a booted application and a reachable database (#{e.class})", false) ]
    end

    def self.check(label, ok)
      { label: label, ok: ok }
    end

    def self.present?(value)
      !value.to_s.empty?
    end
  end
end
