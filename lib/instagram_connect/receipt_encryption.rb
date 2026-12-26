module InstagramConnect
  # Whether a webhook receipt's payload is encrypted at rest.
  #
  # Separate from token encryption (config.encrypt_tokens), which this never
  # reads. The contract with the host is Active Record Encryption: a primary
  # key and key-derivation salt configured in any way Rails supports, or a key
  # passed through config.webhook_receipt_encryption_options, which goes to
  # `encrypts` unchanged (key_provider:, key:, previous: for rotation).
  #
  # config.encrypt_webhook_receipts:
  #   true  - required. With no key available every insert raises, so the
  #           webhook answers 500 and nothing is stored in the clear.
  #   false - off, by the host's own choice.
  #   nil   - encrypt when a key is available; otherwise store in the clear and
  #           say so once at boot. The default, because a host that has never
  #           configured Active Record Encryption must keep receiving webhooks.
  module ReceiptEncryption
    UNENCRYPTED_WARNING =
      "[instagram_connect] webhook receipts are stored unencrypted: Active Record " \
      "Encryption is not configured. Configure it, or set " \
      "config.encrypt_webhook_receipts = false to accept this.".freeze

    module_function

    # :encrypted, :required_but_unavailable, :off or :unavailable.
    def status(config)
      case config.encrypt_webhook_receipts
      when true then available?(config) ? :encrypted : :required_but_unavailable
      when false then :off
      else available?(config) ? :encrypted : :unavailable
      end
    end

    def available?(config)
      options = config.webhook_receipt_encryption_options
      options.key?(:key_provider) || options.key?(:key) ||
        ActiveRecord::Encryption.config.has_primary_key?.present?
    end

    # Declares the attribute encrypted wherever encryption is wanted — including
    # when it is required but unavailable, which is what makes a write fail
    # rather than fall back to plain text.
    def apply!(model, config)
      state = status(config)
      if %i[encrypted required_but_unavailable].include?(state)
        model.encrypts(:payload, **config.webhook_receipt_encryption_options)
      end
      config.logger&.warn(UNENCRYPTED_WARNING) if state == :unavailable
      state
    end
  end
end
