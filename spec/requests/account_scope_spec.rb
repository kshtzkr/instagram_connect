require "rails_helper"

# Two operators, two connected accounts. The engine's own screens look records
# up by id, so which accounts an operator may use has to be said somewhere —
# and until a host says it, every operator the host lets in reaches both.
RSpec.describe "account scoping in the engine screens", type: :request do
  let!(:mine) do
    InstagramConnect::Account.create!(ig_user_id: "IG_MINE", auth_path: "instagram_login", access_token: "tok-mine")
  end
  let!(:theirs) do
    InstagramConnect::Account.create!(ig_user_id: "IG_THEIRS", auth_path: "instagram_login", access_token: "tok-theirs")
  end
  let!(:my_thread) do
    InstagramConnect::Conversation.create!(account: mine, igsid: "CUST_MINE", last_inbound_at: 1.hour.ago,
                                           last_message_preview: "mine preview")
  end
  let!(:their_thread) do
    InstagramConnect::Conversation.create!(account: theirs, igsid: "CUST_THEIRS", last_inbound_at: 1.hour.ago,
                                           last_message_preview: "theirs preview")
  end
  let!(:my_comment) do
    InstagramConnect::Comment.create!(account: mine, comment_id: "c_mine", text: "mine comment")
  end
  let!(:their_comment) do
    InstagramConnect::Comment.create!(account: theirs, comment_id: "c_theirs", text: "theirs comment")
  end

  # The operator is whoever the header names; a real host reads its own session.
  def as(operator)
    { "X-Operator" => operator }
  end

  describe "with no account_scope (the default, and the behaviour before 0.4)" do
    it "lets any operator read another account's thread" do
      get "/instagram/conversations/#{their_thread.id}", headers: as("IG_MINE")

      expect(response).to have_http_status(:ok)
    end

    it "lists every account's threads and comments" do
      get "/instagram/conversations", headers: as("IG_MINE")
      expect(response.body).to include("mine preview").and include("theirs preview")

      get "/instagram/comments", headers: as("IG_MINE")
      expect(response.body).to include("mine comment").and include("theirs comment")
    end

    it "lets any operator reply into another account's thread" do
      expect {
        post "/instagram/conversations/#{their_thread.id}/messages", params: { body: "hi" }, headers: as("IG_MINE")
      }.to change(their_thread.messages, :count).by(1)
    end
  end

  describe "with account_scope configured" do
    before do
      InstagramConnect.configuration.account_scope = lambda {
        InstagramConnect::Account.where(ig_user_id: request.headers["X-Operator"])
      }
    end

    it "lists only the operator's own threads" do
      get "/instagram/conversations", headers: as("IG_MINE")

      expect(response.body).to include("mine preview")
      expect(response.body).not_to include("theirs preview")
    end

    it "shows the operator's own thread" do
      get "/instagram/conversations/#{my_thread.id}", headers: as("IG_MINE")

      expect(response).to have_http_status(:ok)
    end

    it "answers 404 for another account's thread" do
      get "/instagram/conversations/#{their_thread.id}", headers: as("IG_MINE")

      expect(response).to have_http_status(:not_found)
    end

    it "does not clear another account's unread count on the way to that 404" do
      their_thread.update!(unread_count: 3)

      get "/instagram/conversations/#{their_thread.id}", headers: as("IG_MINE")

      expect(their_thread.reload.unread_count).to eq(3)
    end

    it "refuses a reply into another account's thread, and sends nothing" do
      expect {
        post "/instagram/conversations/#{their_thread.id}/messages", params: { body: "hi" }, headers: as("IG_MINE")
      }.not_to change(InstagramConnect::Message, :count)

      expect(response).to have_http_status(:not_found)
      expect(InstagramConnect::SendMessageJob).not_to have_been_enqueued
    end

    it "still lets the operator reply into their own thread" do
      expect {
        post "/instagram/conversations/#{my_thread.id}/messages", params: { body: "hi" }, headers: as("IG_MINE")
      }.to change(my_thread.messages, :count).by(1)
    end

    it "lists only the operator's own comments" do
      get "/instagram/comments", headers: as("IG_MINE")

      expect(response.body).to include("mine comment")
      expect(response.body).not_to include("theirs comment")
    end

    %w[reply hide unhide].each do |action|
      it "refuses to #{action} another account's comment, and calls Meta for nothing" do
        post "/instagram/comments/#{their_comment.id}/#{action}", params: { text: "x" }, headers: as("IG_MINE")

        expect(response).to have_http_status(:not_found)
        expect(a_request(:any, /graph\.instagram\.com/)).not_to have_been_made
      end
    end

    it "refuses to delete another account's comment" do
      delete "/instagram/comments/#{their_comment.id}", headers: as("IG_MINE")

      expect(response).to have_http_status(:not_found)
      expect(InstagramConnect::Comment.exists?(their_comment.id)).to be(true)
    end

    it "still lets the operator moderate their own comment" do
      stub_request(:post, "https://graph.instagram.com/v21.0/c_mine")
        .to_return(status: 200, body: { success: true }.to_json)

      post "/instagram/comments/#{my_comment.id}/hide", headers: as("IG_MINE")

      expect(my_comment.reload.hidden_at).to be_present
    end

    it "publishes from the operator's own account, with that account's token" do
      container = stub_request(:post, "https://graph.instagram.com/v21.0/IG_THEIRS/media")
                  .with(headers: { "Authorization" => "Bearer tok-theirs" })
                  .to_return(status: 200, body: { id: "container" }.to_json)
      stub_request(:post, "https://graph.instagram.com/v21.0/IG_THEIRS/media_publish")
        .to_return(status: 200, body: { id: "post" }.to_json)

      post "/instagram/posts", params: { image_url: "https://img.test/a.jpg", caption: "hi" },
                               headers: as("IG_THEIRS")

      expect(container).to have_been_requested
      expect(a_request(:post, "https://graph.instagram.com/v21.0/IG_MINE/media")).not_to have_been_made
    end

    it "treats an operator with no account as having nothing connected" do
      post "/instagram/posts", params: { image_url: "https://img.test/a.jpg" }, headers: as("NOBODY")

      expect(response).to redirect_to("/instagram/conversations")
      expect(a_request(:any, /graph\.instagram\.com/)).not_to have_been_made
    end
  end

  describe "require_authentication" do
    it "passes when off and no hook is set, leaving authentication to the host" do
      get "/instagram/conversations"

      expect(response).to have_http_status(:ok)
    end

    it "answers 403 when on and no hook is set" do
      InstagramConnect.configuration.require_authentication = true

      get "/instagram/conversations"

      expect(response).to have_http_status(:forbidden)
    end

    it "runs the host's hook when one is set, on or off" do
      InstagramConnect.configuration.require_authentication = true
      InstagramConnect.configuration.authenticate_with = -> { head :unauthorized unless request.headers["X-Operator"] }

      get "/instagram/conversations"
      expect(response).to have_http_status(:unauthorized)

      get "/instagram/conversations", headers: as("IG_MINE")
      expect(response).to have_http_status(:ok)
    end
  end
end
