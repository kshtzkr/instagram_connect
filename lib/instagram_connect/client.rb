require "json"
require "httparty"

module InstagramConnect
  # Thin wrapper over the Meta Graph API, bound to one account's access token.
  # Every call returns a Result — API-level failures never raise, callers branch
  # on success?. The Graph host + version come from the configured auth strategy.
  class Client
    TIMEOUT = 30

    def initialize(access_token:, config: InstagramConnect.configuration, ig_user_id: nil)
      @access_token = access_token
      @config = config
      @ig_user_id = ig_user_id
      @strategy = Auth.for(config)
    end

    # --- Direct messages -------------------------------------------------

    def send_text(recipient_id:, text:, tag: nil)
      send_message(recipient: { id: recipient_id }, message: { text: text }, tag: tag)
    end

    def send_media(recipient_id:, url:, type: "image", tag: nil)
      attachment = { type: type, payload: { url: url } }
      send_message(recipient: { id: recipient_id }, message: { attachment: attachment }, tag: tag)
    end

    def send_reaction(recipient_id:, message_id:, reaction: "love")
      post("/me/messages", {
        recipient: { id: recipient_id },
        sender_action: "react",
        payload: { message_id: message_id, reaction: reaction }
      })
    end

    # Typing indicators and read receipts. Meta is explicit that a sender action
    # request must carry ONLY the recipient and the action — bundling it with a
    # message silently drops one of the two.
    def send_sender_action(recipient_id:, action:)
      post("/me/messages", { recipient: { id: recipient_id }, sender_action: action })
    end

    def send_quick_replies(recipient_id:, text:, replies:, tag: nil)
      quick_replies = Array(replies).map do |reply|
        { content_type: "text", title: reply[:title].to_s[0, 20], payload: reply[:payload].to_s }
      end
      send_message(recipient: { id: recipient_id },
                   message: { text: text, quick_replies: quick_replies }, tag: tag)
    end

    def send_attachment(recipient_id:, attachment_id:, tag: nil)
      send_message(recipient: { id: recipient_id },
                   message: { attachment: { payload: { attachment_id: attachment_id } } }, tag: tag)
    end

    # Uploads bytes to Meta and returns a reusable attachment id.
    #
    # Preferred over handing Meta a signed URL to the host's storage: a signed
    # URL is a bearer capability for a customer's file, sitting on the public
    # internet for as long as its TTL, fetched from an address we do not
    # control. This moves the bytes over an authenticated POST instead, and the
    # returned id can be reused rather than re-uploading the same file.
    # +file+ must be a File or Tempfile — HTTParty builds the multipart body
    # from objects that expose a path, which is also what ActiveStorage's
    # blob.open yields.
    def upload_attachment(file:, type: "image")
      body = {
        platform: "instagram",
        message: { attachment: { type: type, payload: { is_reusable: true } } }.to_json,
        filedata: file
      }
      post_multipart("/me/message_attachments", body)
    end

    # Ice breakers and the persistent menu both live on the messenger profile.
    def set_messenger_profile(**fields)
      post("/me/messenger_profile", fields.merge(platform: "instagram"))
    end

    def messenger_profile(fields:)
      get("/me/messenger_profile", { fields: Array(fields).join(","), platform: "instagram" })
    end

    def delete_messenger_profile(fields:)
      parse(HTTParty.delete(url("/me/messenger_profile"),
                            headers: bearer.merge("Content-Type" => "application/json"),
                            body: { fields: Array(fields), platform: "instagram" }.to_json,
                            timeout: TIMEOUT))
    end

    # One-time private reply to a comment (comment -> DM), valid 7 days.
    # The one DM a comment entitles us to send. It rides the full messaging
    # endpoint (recipient by comment_id), so it can carry quick replies —
    # which is how a comment-triggered funnel opens with buttons.
    def private_reply(comment_id:, text:, quick_replies: nil)
      message = { text: text }
      if quick_replies.present?
        message[:quick_replies] = Array(quick_replies).map do |reply|
          { content_type: "text",
            title: reply[:title].to_s[0, 20],
            payload: reply[:payload].to_s }
        end
      end
      post("/me/messages", { recipient: { comment_id: comment_id }, message: message })
    end

    # --- Comments --------------------------------------------------------

    def reply_comment(comment_id:, text:)
      post("/#{comment_id}/replies", { message: text })
    end

    def hide_comment(comment_id:, hidden: true)
      post("/#{comment_id}", { hide: hidden })
    end

    def delete_comment(comment_id:)
      delete("/#{comment_id}")
    end

    def list_comments(media_id:, limit: 50)
      get("/#{media_id}/comments", { fields: "id,text,username,timestamp,parent_id", limit: limit })
    end

    # --- Publishing ------------------------------------------------------

    def create_media_container(ig_user_id: @ig_user_id, **params)
      post("/#{require_ig_user_id(ig_user_id)}/media", params)
    end

    def publish_media(creation_id:, ig_user_id: @ig_user_id)
      post("/#{require_ig_user_id(ig_user_id)}/media_publish", { creation_id: creation_id })
    end

    def container_status(container_id:)
      get("/#{container_id}", { fields: "status_code,status" })
    end

    def publishing_limit(ig_user_id: @ig_user_id)
      get("/#{require_ig_user_id(ig_user_id)}/content_publishing_limit", { fields: "quota_usage,config" })
    end

    # --- Reads -----------------------------------------------------------

    # Everything the mirror stores about a post: engagement counts come straight
    # off the media node (no insights permission needed for the account's own
    # posts), thumbnail_url is the video poster frame, media_product_type tells
    # FEED from REELS, and children are a carousel's slides.
    MEDIA_FIELDS = "id,caption,media_type,media_url,thumbnail_url,permalink," \
                   "timestamp,like_count,comments_count,media_product_type," \
                   "children{id,media_type,media_url,thumbnail_url}".freeze

    # A story is a media node too, but the engagement fields don't exist on it.
    STORY_FIELDS = "id,caption,media_type,media_url,thumbnail_url,permalink," \
                   "timestamp,media_product_type".freeze

    def list_media(ig_user_id: @ig_user_id, limit: 25)
      get("/#{require_ig_user_id(ig_user_id)}/media",
          { fields: MEDIA_FIELDS, limit: limit })
    end

    # The account's LIVE stories — Meta returns only the ones still inside
    # their 24 hours. Expired stories simply stop appearing here.
    def list_stories(ig_user_id: @ig_user_id, limit: 25)
      get("/#{require_ig_user_id(ig_user_id)}/stories",
          { fields: STORY_FIELDS, limit: limit })
    end

    def media_insights(media_id:, metrics: %w[reach likes comments])
      get("/#{media_id}/insights", { metric: Array(metrics).join(",") })
    end

    # The connected account's own profile. A different call from #profile,
    # which looks up the person on the other end of a thread.
    def account_profile(ig_user_id: @ig_user_id, fields: %w[username name profile_picture_url
                                                            followers_count media_count])
      get("/#{require_ig_user_id(ig_user_id)}", { fields: Array(fields).join(",") })
    end

    def profile(igsid:, fields: %w[name username profile_pic])
      get("/#{igsid}", { fields: Array(fields).join(",") })
    end

    # FB-Login only: the Pages this user administers, with their linked IG
    # business account — used to resolve the account identity after OAuth.
    def list_pages
      get("/me/accounts", { fields: "id,name,access_token,instagram_business_account" })
    end

    # Threads that already exist on the account. Webhooks only ever tell us about
    # NEW activity, so without this an inbox starts empty and stays empty until
    # somebody happens to message in. Meta returns the 20 most recent messages
    # per thread and no more — that is the whole history available to any app.
    #
    # node_id is the object that OWNS the conversations edge, and on the
    # Facebook-Login path that is the PAGE, not the Instagram user — verified
    # in production, where the Instagram user id answered with a capability
    # error while holding a perfectly good Page token.
    # limit defaults LOW deliberately, and shrinks further on refusal. Meta
    # rejected 50 outright on a live account with "Please reduce the amount of
    # data you're asking for" — then rejected 20 as well on a Page with a deep
    # Messenger history. The edge is priced per row, the cursor walk means a
    # small page costs nothing but round trips, and updated_time is gone
    # because nothing ever read it.
    def list_conversations(node_id: @ig_user_id, limit: 10)
      path = "/#{require_ig_user_id(node_id)}/conversations"
      result = collect(path, { platform: "instagram", fields: "id", limit: limit })
      return result if result.success? || !reduce_data_error?(result)

      # One retry at the smallest useful page. If Meta refuses even this, the
      # caller's error handling reports Meta's own words as usual.
      collect(path, { platform: "instagram", fields: "id", limit: 2 })
    end

    def conversation_messages(conversation_id:, limit: 20)
      get("/#{conversation_id}",
          { fields: "messages.limit(#{limit}){id,created_time,from,to,message}" })
    end

    # One Page by id. /me/accounts answers for the Pages a token may *enumerate*;
    # this answers for a Page it may *read*. Those are not the same set — a Page
    # granted through the Login-for-Business asset picker is readable here while
    # absent from the listing.
    def page(page_id)
      get("/#{page_id}", { fields: "id,name,access_token,instagram_business_account" })
    end

    # The asset ids this token actually carries, from Meta's own record of the
    # consent. Needs no permission beyond the app's own credentials.
    def granted_asset_ids
      result = get("/debug_token", { input_token: access_token,
                                     access_token: "#{config.app_id}|#{config.app_secret}" })
      return [] unless result.success?

      Array(result.data.dig("data", "granular_scopes"))
        .flat_map { |scope| Array(scope["target_ids"]) }
        .uniq
    end

    # Walks a Graph collection to the end, following Meta's own cursors.
    #
    # Offsets are not safe here: a collection can shift between calls, so an
    # offset silently skips or repeats rows. +limit_pages+ exists because these
    # collections can be unbounded and every page spends rate budget.
    def each_page(path, query = {}, limit_pages: 25)
      cursor = nil
      pages = 0

      while pages < limit_pages
        page_query = cursor ? query.merge(after: cursor) : query
        result = get(path, page_query)
        return result unless result.success?

        yield result
        pages += 1
        cursor = result.next_cursor
        break if cursor.nil?
      end

      Result.ok(data: { "pages" => pages })
    end

    # Every record across every page, for callers that just want the list.
    def collect(path, query = {}, limit_pages: 25)
      records = []
      result = each_page(path, query, limit_pages: limit_pages) { |page| records.concat(page.records) }
      return result if result.failure?

      Result.ok(data: { "data" => records })
    end

    # The token goes to this account's Graph host and nowhere else: a URL on
    # any other host, or a redirect to one, is fetched without it.
    def fetch_media_binary(url:)
      response = Media::SafeFetch.call(url, max_bytes: config.media_max_bytes, headers: bearer,
                                            headers_for: URI.parse(strategy.graph_host).host, config: config)
      unless response.ok?
        return Result.error("media fetch failed: #{response.error}", error_code: response.status)
      end

      Result.ok(data: { body: response.body, mime: response.content_type, size: response.body.bytesize })
    end

    private

    attr_reader :access_token, :config, :strategy

    def send_message(recipient:, message:, tag: nil)
      body = { recipient: recipient, message: message }
      if tag
        body[:messaging_type] = "MESSAGE_TAG"
        body[:tag] = tag
      end
      post("/me/messages", body)
    end

    def require_ig_user_id(value)
      value || raise(ConfigurationError, "ig_user_id is required for this call")
    end

    def get(path, query = {})
      parse(HTTParty.get(url(path), headers: bearer, query: query, timeout: TIMEOUT))
    end

    def post(path, body = {})
      parse(HTTParty.post(url(path),
                          headers: bearer.merge("Content-Type" => "application/json"),
                          body: body.to_json, timeout: TIMEOUT))
    end

    def delete(path)
      parse(HTTParty.delete(url(path), headers: bearer, timeout: TIMEOUT))
    end

    # multipart/form-data rather than JSON. The Attachment Upload API takes raw
    # bytes, which a JSON body cannot carry.
    def post_multipart(path, body)
      parse(HTTParty.post(url(path), headers: bearer, body: body,
                          multipart: true, timeout: TIMEOUT))
    end

    # Meta's "please reduce the amount of data" comes back as error code 1
    # (GraphMethodException varies), so match the message — it is the one
    # documented, stable part of the refusal.
    def reduce_data_error?(result)
      result.error_message.to_s.include?("reduce the amount of data")
    end

    def url(path)
      "#{strategy.graph_host}/#{config.graph_version}#{path}"
    end

    def bearer
      { "Authorization" => "Bearer #{access_token}" }
    end

    # Parsed here rather than through HTTParty: its parser passes an option
    # that json 3 rejects, which turned every Graph call into an ArgumentError.
    def self.parse_body(response)
      Hash.try_convert(JSON.parse(response.body.to_s)) || {}
    rescue JSON::ParserError
      {}
    end

    def parse(response)
      data = self.class.parse_body(response)
      usage = Usage.from_headers(response.headers)
      if response.success?
        Result.ok(id: data["message_id"] || data["id"], data: data, usage: usage)
      else
        err = data["error"].is_a?(Hash) ? data["error"] : {}
        Result.error(err["message"] || "HTTP #{response.code}",
                     error_code: err["code"],
                     # Meta names the wait in the error when it has one; when it
                     # does not, the usage header's estimate is the next best
                     # thing and is better than an invented backoff.
                     retry_after: err.dig("error_data", "retry_after") || usage&.retry_after,
                     data: data,
                     usage: usage)
      end
    end
  end
end
