module InstagramConnect
  # Turns an OAuth authorization code into persisted Accounts: every Instagram
  # account the consent covers, one per linked Page. Extracted from the callback
  # controller so the flow is unit-testable without the HTTP layer.
  class Connect
    def self.call(code:, redirect_uri:, config: InstagramConnect.configuration, connected_by_id: nil)
      new(config).call(code: code, redirect_uri: redirect_uri, connected_by_id: connected_by_id)
    end

    def initialize(config)
      @config = config
      @strategy = Auth.for(config)
    end

    # Returns the first account linked. An account this consent leaves out keeps
    # its row untouched.
    def call(code:, redirect_uri:, connected_by_id: nil)
      data = @strategy.exchange_code(code: code, redirect_uri: redirect_uri)
      resolve_identities(data).map { |identity| link(identity, data, connected_by_id) }.first
    end

    private

    def link(identity, data, connected_by_id)
      account = Account.find_or_initialize_by(ig_user_id: identity[:ig_user_id])
      account.assign_attributes(
        auth_path: @config.auth_path.to_s,
        access_token: data[:access_token],
        # A Page token does not expire; the user token's date would be wrong here.
        token_expires_at: (data[:expires_at] unless identity[:page_access_token]),
        page_id: identity[:page_id],
        active: true,
        needs_reconnect: false,
        readiness_error: nil
      )
      # The Page token outranks access_token, so a dead one left here would
      # outlive the reconnect meant to replace it.
      account.assign_attributes(identity.slice(:username, :page_access_token).compact)
      account.connected_by_id = connected_by_id unless connected_by_id.nil?
      account.save!
      # Webhooks only announce new activity, so without these the operator
      # connects and stares at an empty inbox and feed beside an Instagram
      # account full of both.
      SyncConversationsJob.perform_later(account.id)
      SyncMediaJob.perform_later(account.id, full: true)
      account
    end

    # IG-Login returns the IG user id directly. FB-Login does not, so we look up
    # the Pages the operator granted and read each one's linked IG account.
    def resolve_identities(data)
      return [ { ig_user_id: data[:ig_user_id], page_id: data[:page_id] } ] if data[:ig_user_id]

      client = Client.new(access_token: data[:access_token], config: @config)
      pages = candidate_pages(client).select { |p| p["instagram_business_account"] }
      if pages.empty?
        raise ConfigurationError,
          "connected, but no Page with a linked Instagram business account was found — " \
          "checked the Pages this token can list and the assets it was granted"
      end

      pages.map do |page|
        { ig_user_id: page.dig("instagram_business_account", "id").to_s,
          username: page.dig("instagram_business_account", "username"),
          page_id: page["id"].to_s, page_access_token: page["access_token"] }
      end
    end

    # /me/accounts lists only the Pages a token may enumerate, and a Page granted
    # through the Login-for-Business asset picker is not one of them — the list
    # comes back without it while the Page itself reads fine. So also ask the
    # token which assets it carries and read the ones the listing left out.
    def candidate_pages(client)
      listed = client.list_pages
      unless listed.success?
        raise ApiError, "could not read Pages from Instagram: #{listed.error_message}"
      end

      pages = Array(listed.data["data"])
      unlisted = client.granted_asset_ids.map(&:to_s) - pages.map { |p| p["id"].to_s }
      pages + unlisted.filter_map do |id|
        result = client.page(id)
        result.data if result.success?
      end
    end
  end
end
