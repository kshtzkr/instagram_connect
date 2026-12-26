require "rails_helper"
require "instagram_connect/cli"

# .run answers "will the gem work at all". .production answers "what should an
# operator know before this takes real customers" — choices a host may have
# made on purpose, said out loud rather than discovered later.
RSpec.describe InstagramConnect::Doctor, ".production" do
  let(:config) { InstagramConnect::Configuration.new }

  def finding(text)
    described_class.production(config: config).find { |check| check[:label].include?(text) }
  end

  it "leaves .run exactly as it was" do
    expect(described_class.run(config: config).map { |c| c[:label] }).to eq(
      [ "auth_path is valid", "app_id is set", "app_secret is set", "verify_token is set" ]
    )
  end

  describe "authentication" do
    it "warns when no hook is set, and says when that is expected" do
      expect(finding("authenticate_with")).to include(ok: false)
      expect(finding("authenticate_with")[:label]).to include("parent controller authenticates")
    end

    it "passes when a hook is set" do
      config.authenticate_with = -> { }

      expect(finding("authenticate_with")).to include(ok: true)
    end
  end

  describe "account-level authorization" do
    it "warns, in plain words, when account_scope is not set" do
      expect(finding("account_scope")).to include(ok: false)
      expect(finding("account_scope")[:label])
        .to include("every signed-in operator can use every connected account")
    end

    it "passes when account_scope is set" do
      config.account_scope = -> { InstagramConnect::Account.all }

      expect(finding("account_scope")).to include(ok: true)
    end
  end

  describe "receipt encryption" do
    it "passes when receipts are encrypted" do
      expect(finding("encrypted at rest")).to include(ok: true)
    end

    it "warns when the host turned it off" do
      config.encrypt_webhook_receipts = false

      expect(finding("encrypt_webhook_receipts is false")).to include(ok: false)
    end

    it "warns when the host has no encryption configured" do
      allow(ActiveRecord::Encryption.config).to receive(:has_primary_key?).and_return(nil)

      expect(finding("Active Record Encryption is not configured")).to include(ok: false)
    end

    it "reports required-but-unavailable as refusing webhooks" do
      allow(ActiveRecord::Encryption.config).to receive(:has_primary_key?).and_return(nil)
      config.encrypt_webhook_receipts = true

      expect(finding("webhooks are refused")).to include(ok: false)
    end
  end

  describe "recovery" do
    it "passes when nothing is waiting" do
      expect(finding("overdue or dead")).to include(ok: true)
    end

    it "fails when a receipt is overdue, with the count" do
      InstagramConnect::WebhookReceipt.create!(payload: "{}", received_at: 10.minutes.ago)

      expect(finding("overdue or dead")).to include(ok: false)
      expect(finding("overdue or dead")[:label]).to include("1 overdue, 0 dead")
    end

    it "fails when a receipt is dead" do
      InstagramConnect::WebhookReceipt.create!(payload: "{}", received_at: 1.hour.ago, attempts: 5)

      expect(finding("overdue or dead")[:label]).to include("0 overdue, 1 dead")
      expect(finding("overdue or dead")).to include(ok: false)
    end
  end

  it "says so, rather than raising, where there is no application or database to read" do
    allow(InstagramConnect).to receive(:recovery_status).and_raise(NameError, "uninitialized constant")

    checks = described_class.production(config: config)

    expect(checks.size).to eq(3)
    expect(checks.last).to include(ok: false)
    expect(checks.last[:label]).to include("need a booted application").and include("NameError")
  end

  describe "the doctor command" do
    it "prints the production findings as warnings" do
      expect { InstagramConnect::CLI.start([ "doctor" ]) }
        .to output(/WARNING\s+account_scope is set/).to_stdout
    end

    it "prints a production finding that passes as OK" do
      expect { InstagramConnect::CLI.start([ "doctor" ]) }
        .to output(/OK\s+webhook receipts are encrypted at rest/).to_stdout
    end
  end
end
