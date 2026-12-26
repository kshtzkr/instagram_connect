require "rails_helper"

# Whether a stored webhook is encrypted is its own setting, with its own
# contract, and it must never quietly fall back to plain text when a host said
# encryption is required.
RSpec.describe InstagramConnect::ReceiptEncryption do
  let(:config) { InstagramConnect::Configuration.new.tap { |c| c.logger = Logger.new(log) } }
  let(:log) { StringIO.new }

  # A model on the same table with no encryption declared yet, so each example
  # can apply one mode and read back what actually reached the column.
  def fresh_model
    Class.new(InstagramConnect::ApplicationRecord) do
      self.table_name = "instagram_connect_webhook_receipts"
      def self.name = "Receipt"
    end
  end

  def store(model)
    model.create!(payload: '{"text":"my passport number"}', received_at: Time.current)
    model.connection.select_value("SELECT payload FROM instagram_connect_webhook_receipts")
  end

  def without_host_keys
    allow(ActiveRecord::Encryption.config).to receive(:has_primary_key?).and_return(nil)
  end

  describe "left unset (the default)" do
    it "encrypts when the host has Active Record Encryption configured" do
      model = fresh_model

      expect(described_class.apply!(model, config)).to eq(:encrypted)
      expect(store(model)).not_to include("passport")
      expect(model.sole.payload).to include("passport")
      expect(log.string).to be_empty
    end

    it "stores in the clear, and says so, when the host has none" do
      without_host_keys
      model = fresh_model

      expect(described_class.apply!(model, config)).to eq(:unavailable)
      expect(store(model)).to include("passport")
      expect(log.string).to include("webhook receipts are stored unencrypted")
    end

    it "does not need a logger to do so" do
      without_host_keys
      config.logger = nil

      expect(described_class.apply!(fresh_model, config)).to eq(:unavailable)
    end
  end

  describe "set to true (required)" do
    before { config.encrypt_webhook_receipts = true }

    it "encrypts when a key is available" do
      model = fresh_model

      expect(described_class.apply!(model, config)).to eq(:encrypted)
      expect(store(model)).not_to include("passport")
    end

    it "refuses to store anything when no key can be produced" do
      without_host_keys
      keyless = Class.new do
        def encryption_key = raise(ActiveRecord::Encryption::Errors::Configuration, "no key")
      end.new
      model = fresh_model

      expect(described_class.status(config)).to eq(:required_but_unavailable)

      config.webhook_receipt_encryption_options = { key_provider: keyless }
      described_class.apply!(model, config)

      expect { store(model) }.to raise_error(ActiveRecord::Encryption::Errors::Configuration)
      expect(model.count).to eq(0)
    end

    it "declares the attribute encrypted even with no key, so a write cannot fall back to plain text" do
      without_host_keys
      model = fresh_model

      expect(described_class.apply!(model, config)).to eq(:required_but_unavailable)
      expect(model.encrypted_attributes).to include(:payload)
      expect(log.string).to be_empty
    end
  end

  describe "set to false (the host's own choice)" do
    it "stores in the clear without a warning" do
      config.encrypt_webhook_receipts = false
      model = fresh_model

      expect(described_class.apply!(model, config)).to eq(:off)
      expect(store(model)).to include("passport")
      expect(log.string).to be_empty
    end
  end

  describe "a host with its own key arrangement" do
    it "counts a key provider passed in the options as available" do
      without_host_keys
      config.webhook_receipt_encryption_options = {
        key_provider: ActiveRecord::Encryption::DerivedSecretKeyProvider.new("a host secret of its own")
      }
      model = fresh_model

      expect(described_class.apply!(model, config)).to eq(:encrypted)
      expect(store(model)).not_to include("passport")
      expect(model.sole.payload).to include("passport")
    end

    it "counts an explicit key the same way" do
      without_host_keys
      config.webhook_receipt_encryption_options = { key: "an explicit key of exactly 32 by" }

      expect(described_class.status(config)).to eq(:encrypted)
    end
  end

  it "never reads the token-encryption setting" do
    config.encrypt_tokens = false

    expect(described_class.status(config)).to eq(:encrypted)
  end
end
