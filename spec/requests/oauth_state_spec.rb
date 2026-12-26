require "rails_helper"

# The state is what ties a callback to the operator who started the flow.
# Compared with to_s on both sides, no state at all matched ("" == ""), so a
# forged callback carrying only a code could link an attacker's account.
RSpec.describe "OAuth state", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  def stub_exchange
    stub_request(:post, "https://api.instagram.com/oauth/access_token")
      .to_return(status: 200, body: { access_token: "short", user_id: 999 }.to_json)
    stub_request(:get, "https://graph.instagram.com/access_token")
      .with(query: hash_including("grant_type" => "ig_exchange_token"))
      .to_return(status: 200, body: { access_token: "long", expires_in: 5_184_000 }.to_json)
  end

  def start_and_capture_state
    get "/instagram/oauth/start"
    Rack::Utils.parse_query(URI(response.location).query)["state"]
  end

  def connected?
    InstagramConnect::Account.exists?(ig_user_id: "999")
  end

  it "rejects a callback when no flow was ever started" do
    stub_exchange

    get "/instagram/oauth/callback", params: { code: "abc" }

    expect(response).to redirect_to("/")
    expect(flash[:alert]).to include("state mismatch")
    expect(connected?).to be(false)
  end

  it "rejects a callback that carries no state after a flow was started" do
    stub_exchange
    start_and_capture_state

    get "/instagram/oauth/callback", params: { code: "abc" }

    expect(flash[:alert]).to include("state mismatch")
    expect(connected?).to be(false)
  end

  it "accepts a state once, and never again" do
    stub_exchange
    state = start_and_capture_state

    get "/instagram/oauth/callback", params: { code: "abc", state: state }
    expect(connected?).to be(true)

    InstagramConnect::Account.delete_all
    get "/instagram/oauth/callback", params: { code: "abc", state: state }
    expect(flash[:alert]).to include("state mismatch")
    expect(connected?).to be(false)
  end

  it "spends the state even when the callback fails" do
    stub_exchange
    state = start_and_capture_state

    get "/instagram/oauth/callback", params: { code: "abc", state: "tampered" }
    get "/instagram/oauth/callback", params: { code: "abc", state: state }

    expect(flash[:alert]).to include("state mismatch")
    expect(connected?).to be(false)
  end

  it "rejects a state older than ten minutes" do
    stub_exchange
    state = start_and_capture_state

    travel_to(11.minutes.from_now) do
      get "/instagram/oauth/callback", params: { code: "abc", state: state }
    end

    expect(flash[:alert]).to include("state mismatch")
    expect(connected?).to be(false)
  end

  it "accepts a state inside its ten minutes" do
    stub_exchange
    state = start_and_capture_state

    travel_to(9.minutes.from_now) do
      get "/instagram/oauth/callback", params: { code: "abc", state: state }
    end

    expect(connected?).to be(true)
  end

  it "keeps the session key a host may already guard on" do
    start_and_capture_state

    expect(session[:instagram_connect_oauth_state]).to be_a(String).and be_present
  end
end
