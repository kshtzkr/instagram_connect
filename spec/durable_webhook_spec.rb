require "rails_helper"

# The 200 must not go out before the delivery is somewhere durable: Meta does
# not re-send what it was told arrived. Driven through the controller's Rack
# endpoint so each example can choose the Active Job adapter a host might run.
RSpec.describe "durable webhook ingestion" do
  include ActiveSupport::Testing::TimeHelpers

  let!(:account) do
    InstagramConnect::Account.create!(ig_user_id: "IGACC", auth_path: "instagram_login", access_token: "t")
  end

  let(:raw) do
    { object: "instagram", entry: [ {
      id: "IGACC",
      messaging: [ { sender: { id: "CUST" }, recipient: { id: "IGACC" },
                     message: { mid: "m1", text: "my passport number is X123" } } ]
    } ] }.to_json
  end

  def deliver(body = raw)
    env = Rack::MockRequest.env_for(
      "/instagram/webhooks", method: "POST", input: body, "CONTENT_TYPE" => "application/json",
      "HTTP_X_HUB_SIGNATURE_256" => "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', 'SECRET', body)}"
    )
    InstagramConnect::WebhooksController.action(:receive).call(env).first
  end

  def enqueued
    ActiveJob::Base.queue_adapter.enqueued_jobs
  end

  def stored_column
    InstagramConnect::WebhookReceipt.connection.select_value(
      "SELECT payload FROM instagram_connect_webhook_receipts"
    )
  end

  it "stores the verified body before answering, and enqueues only its id" do
    expect(deliver).to eq(200)

    receipt = InstagramConnect::WebhookReceipt.sole
    expect(receipt.payload).to eq(raw)
    expect(enqueued.size).to eq(1)
    expect(enqueued.first["job_class"]).to eq("InstagramConnect::IngestJob")
    expect(enqueued.first["arguments"].to_s).to include(receipt.id.to_s)
    expect(enqueued.first["arguments"].to_s).not_to include("passport")
  end

  it "encrypts the stored body when the host has Active Record Encryption" do
    deliver

    expect(stored_column).not_to include("passport")
    expect(InstagramConnect::WebhookReceipt.sole.payload).to include("passport")
  end

  it "banks the events and removes the receipt when the job runs" do
    deliver

    expect {
      InstagramConnect::IngestJob.perform_now("receipt_id" => InstagramConnect::WebhookReceipt.sole.id)
    }.to change(InstagramConnect::Message, :count).by(1)
    expect(InstagramConnect::WebhookReceipt.count).to eq(0)
  end

  it "does not acknowledge a delivery it could not store" do
    allow(InstagramConnect::WebhookReceipt).to receive(:create!)
      .and_raise(ActiveRecord::ConnectionNotEstablished, "db down")

    expect { deliver }.to raise_error(ActiveRecord::ConnectionNotEstablished)
    expect(enqueued).to be_empty
  end

  it "acknowledges and keeps the receipt when the queue cannot take the job" do
    log = StringIO.new
    InstagramConnect.configuration.logger = Logger.new(log)
    allow(InstagramConnect::IngestJob).to receive(:perform_later).and_raise(RuntimeError, "queue down")

    expect(deliver).to eq(200)

    receipt = InstagramConnect::WebhookReceipt.sole
    expect(log.string).to include("receipt=#{receipt.id} stored but not enqueued: RuntimeError")
    expect(log.string).not_to include("passport")
  end

  it "survives a queue failure when the host configured no logger" do
    InstagramConnect.configuration.logger = nil
    allow(InstagramConnect::IngestJob).to receive(:perform_later).and_raise(RuntimeError, "queue down")

    expect(deliver).to eq(200)
  end

  it "recovers a delivery whose job was lost, on the next replay run" do
    allow(InstagramConnect::IngestJob).to receive(:perform_later).and_raise(RuntimeError, "queue down")
    deliver

    travel_to(6.minutes.from_now) do
      expect { InstagramConnect::ReplayEventsJob.perform_now }
        .to change(InstagramConnect::Message, :count).by(1)
    end
    expect(InstagramConnect::WebhookReceipt.count).to eq(0)
  end

  it "does nothing for a receipt recovery already finished" do
    expect { InstagramConnect::IngestJob.perform_now("receipt_id" => 0) }
      .not_to change(InstagramConnect::Message, :count)
  end

  it "does nothing for a receipt another runner holds" do
    deliver
    receipt = InstagramConnect::WebhookReceipt.sole.tap(&:claim!)

    expect { InstagramConnect::IngestJob.perform_now("receipt_id" => receipt.id) }
      .not_to change(InstagramConnect::Message, :count)
    expect(InstagramConnect::WebhookReceipt.exists?(receipt.id)).to be(true)
  end

  it "still runs a job enqueued by a version before 0.4, payload and all" do
    expect { InstagramConnect::IngestJob.perform_now(JSON.parse(raw)) }
      .to change(InstagramConnect::Message, :count).by(1)
  end

  it "is a harmless no-op when a version before 0.4 runs a job enqueued by this one" do
    expect { InstagramConnect::Ingest.call(payload: { "receipt_id" => 7 }) }
      .not_to change(InstagramConnect::Message, :count)
  end

  it "never logs the job's arguments" do
    expect(InstagramConnect::IngestJob.log_arguments).to be(false)
  end

  [ "[1]", '"text"', "null", "12" ].each do |body|
    it "refuses JSON that is not an object: #{body}" do
      expect(deliver(body)).to eq(400)
      expect(InstagramConnect::WebhookReceipt.count).to eq(0)
    end
  end

  describe "under other Active Job adapters" do
    # Rails 7.1's test helper forces its own adapter in front of the configured
    # one. It is lifted for the example and put back exactly as it was. Only
    # the base class is touched: the gem's jobs inherit from it.
    around do |example|
      forced = ActiveJob::Base._test_adapter
      ActiveJob::Base.disable_test_adapter
      original = ActiveJob::Base.queue_adapter
      example.run
    ensure
      ActiveJob::Base.queue_adapter = original
      ActiveJob::Base.enable_test_adapter(forced) if forced
    end

    # These adapters really run the follow-on profile lookup the first message
    # in a thread enqueues.
    before do
      stub_request(:get, "https://graph.instagram.com/v21.0/CUST")
        .with(query: hash_including({}))
        .to_return(status: 200, body: { username: "cust" }.to_json)
    end

    it "ends in a stored message with the inline adapter" do
      ActiveJob::Base.queue_adapter = :inline

      expect { expect(deliver).to eq(200) }.to change(InstagramConnect::Message, :count).by(1)
      expect(InstagramConnect::WebhookReceipt.count).to eq(0)
    end

    it "ends in a stored message with the async adapter" do
      skip "an in-memory SQLite database is private to one connection" unless ENV["INSTAGRAM_CONNECT_TEST_DATABASE_URL"]

      ActiveJob::Base.queue_adapter = :async
      expect(deliver).to eq(200)
      ActiveJob::Base.queue_adapter.shutdown(wait: true)

      expect(InstagramConnect::Message.count).to eq(1)
      expect(InstagramConnect::WebhookReceipt.count).to eq(0)
    end
  end
end
