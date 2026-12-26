require "instagram_connect"

# json 3 rejects the `quirks_mode` option HTTParty <= 0.24 passes to JSON.parse,
# so reading `parsed_response` raised ArgumentError on every Graph call. The
# gem parses the body itself; these pin that it never goes back.
RSpec.describe InstagramConnect::Client, ".parse_body" do
  let(:response) { Struct.new(:body) }

  it "parses a JSON object" do
    expect(described_class.parse_body(response.new('{"id":"1"}'))).to eq("id" => "1")
  end

  it "answers an empty hash for JSON that is not an object" do
    expect(described_class.parse_body(response.new("[1,2]"))).to eq({})
  end

  it "answers an empty hash for a body that is not JSON, or is missing" do
    expect(described_class.parse_body(response.new("<html>502</html>"))).to eq({})
    expect(described_class.parse_body(response.new(nil))).to eq({})
  end

  it "never asks HTTParty to parse" do
    config = InstagramConnect::Configuration.new.tap { |c| c.app_id = "A"; c.app_secret = "S" }
    client = described_class.new(access_token: "TOK", config: config, ig_user_id: "IGID")
    stub_request(:get, "https://graph.instagram.com/v21.0/IGID/media")
      .with(query: hash_including({}))
      .to_return(status: 200, body: { data: [ { id: "m1" } ] }.to_json,
                 headers: { "Content-Type" => "application/json" })
    expect_any_instance_of(HTTParty::Response).not_to receive(:parsed_response)

    expect(client.list_media.records.first["id"]).to eq("m1")
  end
end
