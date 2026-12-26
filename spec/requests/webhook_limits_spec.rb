require "rails_helper"

# The webhook endpoint is public. Before a signature is even checked, Rails
# reads the whole body to log its parameters — so an unbounded request costs
# memory and an HMAC over all of it, and the log line carries message text.
RSpec.describe "webhook request limits", type: :request do
  def sign(raw)
    "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', 'SECRET', raw)}"
  end

  # A request straight into the controller's Rack endpoint, so the body stream
  # and headers are exactly what the spec says — including no Content-Length.
  def rack_post(raw, input: StringIO.new(raw), content_length: raw.bytesize.to_s, extra: {})
    env = Rack::MockRequest.env_for(
      "/instagram/webhooks", method: "POST", input: input,
      "CONTENT_TYPE" => "application/json", "HTTP_X_HUB_SIGNATURE_256" => sign(raw)
    )
    content_length ? env["CONTENT_LENGTH"] = content_length : env.delete("CONTENT_LENGTH")
    env.merge!(extra)
    InstagramConnect::WebhooksController.action(:receive).call(env).first
  end

  let(:body) { { object: "instagram", entry: [] }.to_json }

  before { InstagramConnect.configuration.webhook_max_bytes = 64 }

  it "accepts a signed body at the limit" do
    padded = body.ljust(64)

    expect(rack_post(padded)).to eq(200)
  end

  it "refuses a body one byte over the limit" do
    expect(rack_post(body.ljust(65))).to eq(413)
  end

  it "refuses an oversized chunked body that carries no Content-Length" do
    oversized = body.ljust(500)

    status = rack_post(oversized, content_length: nil, extra: { "HTTP_TRANSFER_ENCODING" => "chunked" })

    expect(status).to eq(413)
  end

  it "refuses on Content-Length alone, without reading the body" do
    stream = StringIO.new(body)

    status = rack_post(body, input: stream, content_length: "1000000")

    expect(status).to eq(413)
    expect(stream.pos).to eq(0)
  end

  it "reads no more than one byte past the limit from the stream" do
    stream = StringIO.new("x" * 10_000)

    rack_post("x" * 10_000, input: stream, content_length: nil)

    expect(stream.pos).to eq(65)
  end

  it "reads no more than one byte past the limit from a chunked stream either" do
    stream = StringIO.new("x" * 10_000)

    status = rack_post("x" * 10_000, input: stream, content_length: nil,
                                     extra: { "HTTP_TRANSFER_ENCODING" => "chunked" })

    expect(status).to eq(413)
    expect(stream.pos).to eq(65)
  end

  it "still verifies a body another layer already read, when the stream can rewind" do
    stream = StringIO.new(body)
    stream.read

    expect(rack_post(body, input: stream)).to eq(200)
  end

  it "reads a stream that cannot rewind from where it stands" do
    stream = Class.new do
      def initialize(raw) = @io = StringIO.new(raw)
      def read(*args) = @io.read(*args)
    end.new(body)

    expect(rack_post(body, input: stream)).to eq(200)
  end

  it "uses the body a host layer has already captured" do
    stream = StringIO.new("consumed elsewhere")
    stream.read

    expect(rack_post(body, input: stream, extra: { "RAW_POST_DATA" => body })).to eq(200)
  end

  it "answers the verify handshake when the request has no body stream at all" do
    env = Rack::MockRequest.env_for(
      "/instagram/webhooks?hub.mode=subscribe&hub.verify_token=VERIFY&hub.challenge=42", method: "GET"
    )
    env.delete("rack.input")

    status, _headers, response = InstagramConnect::WebhooksController.action(:verify).call(env)

    expect(status).to eq(200)
    expect(response.body).to eq("42")
  end

  describe "the request log" do
    def logged_params
      seen = nil
      subscriber = ActiveSupport::Notifications.subscribe("start_processing.action_controller") do |*, payload|
        seen = payload[:params]
      end
      yield
      seen
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    before { InstagramConnect.configuration.webhook_max_bytes = 10_000 }

    it "does not carry message text" do
      raw = { object: "instagram", entry: [ { id: "IG", messaging: [ { message: { text: "my passport number" } } ] } ] }.to_json

      params = logged_params do
        post "/instagram/webhooks", params: raw,
             headers: { "X-Hub-Signature-256" => sign(raw), "Content-Type" => "application/json" }
      end

      expect(response).to have_http_status(:ok)
      expect(params.to_s).not_to include("passport")
      expect(params["entry"]).to eq("[FILTERED]")
    end

    it "keeps the host's own parameter filters" do
      params = logged_params do
        get "/instagram/webhooks", params: { "hub.mode" => "subscribe", "hub.verify_token" => "VERIFY",
                                             "hub.challenge" => "42" }
      end

      expect(params["hub.verify_token"]).to eq("[FILTERED]")
      expect(params["hub.challenge"]).to eq("42")
    end
  end

  describe "the verify handshake" do
    it "compares the token in constant time" do
      expect(ActiveSupport::SecurityUtils).to receive(:secure_compare).with("VERIFY", "VERIFY").and_call_original

      get "/instagram/webhooks", params: { "hub.mode" => "subscribe", "hub.verify_token" => "VERIFY",
                                           "hub.challenge" => "42" }

      expect(response.body).to eq("42")
    end
  end
end
