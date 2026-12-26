module InstagramConnect
  # Re-runs banked webhook events through the current handlers.
  #
  # This is the payoff for storing raw payloads. Two situations need it, and
  # neither is recoverable any other way, because Meta does not re-deliver:
  #
  #   - A field was subscribed before the gem could parse it. Its events banked
  #     as `unhandled`; once the handler ships, replay them and the history is
  #     complete rather than starting from the deploy.
  #   - A handler had a bug. The events are marked `failed` with the error;
  #     fix the bug, replay, and no data was lost in between.
  #
  # It is also the recovery path for deliveries that were acknowledged but
  # whose job never finished (see WebhookReceipt). Nothing in the gem schedules
  # this job: a host runs it on whatever scheduler it has, every few minutes.
  #
  # Replaying is safe to repeat, and safe to run from several processes at
  # once: handlers write through the same upserts and unique indexes the live
  # path uses, and every row is taken with a conditional update.
  class ReplayEventsJob < ApplicationJob
    queue_as :default

    # A pending event younger than this may still be in the live job's hands.
    PENDING_GRACE = 5 * 60
    # Past this age a recovered event is history, not news for the host.
    CALLBACK_WINDOW = 24 * 60 * 60

    def perform(field: nil, since: nil, limit: 500, config: nil)
      configuration = config || InstagramConnect.configuration

      # Deliveries that were acknowledged but whose job never finished.
      WebhookReceipt.recover(config: configuration, limit: limit)

      scope = workable
      scope = scope.for_field(field) if field.present?
      scope = scope.where(created_at: since..) if since.present?

      # Least-attempted first, so a row that keeps failing sinks to the back
      # instead of standing in front of rows that would succeed.
      scope.order(:attempts, :id).limit(limit).each do |event|
        replay(event, configuration)
      end
    end

    private

    # Only rows that can make progress: a field with a handler, an account that
    # exists. The rest stay banked, and no longer fill the batch ahead of rows
    # that can.
    def workable
      WebhookEvent.replayable
                  .where(field: Ingest::Registry.handled_fields)
                  .where(account_id: Account.select(:id))
                  .where("status <> 'pending' OR received_at < ?", Time.current - PENDING_GRACE)
    end

    def replay(event, configuration)
      return unless take(event)

      started_at = Time.current
      envelope = Ingest::Envelope.new(
        account: event.account, object: event.object, field: event.field,
        event_type: event.event_type, event: event.payload, entry_id: event.entry_id,
        occurred_at: event.occurred_at, config: configuration
      )
      handler = Ingest::Registry.handler_for(event.field).new(envelope)
      subject = handler.call
      return unless event.mark_processed!(subject)

      announce(handler.notification, event, subject, started_at, configuration)
    rescue StandardError => e
      event.mark_failed!(e)
      configuration.logger&.error(
        "[InstagramConnect] replay failed for event=#{event.id} field=#{event.field}: " \
        "#{e.class}: #{e.message}"
      )
    end

    # Counts the attempt and, in the same statement, makes sure no other replay
    # run has taken this row since it was read.
    def take(event)
      WebhookEvent.where(id: event.id, attempts: event.attempts)
                  .update_all("attempts = attempts + 1") == 1
    end

    # The host callback, at most once and only when it is still news: an event
    # under a day old whose row this run created. A comment a sync already
    # imported and announced, or a message an earlier attempt stored, is
    # completed without telling the host a second time — a missed automation
    # is recoverable, a second automated message to a customer is not.
    def announce(notification, event, subject, started_at, configuration)
      return if notification.nil?
      return if (event.occurred_at || event.received_at) < Time.current - CALLBACK_WINDOW
      return if subject && subject.created_at < started_at

      callback, argument = notification
      callback.call(argument) if callback.respond_to?(:call)
    rescue StandardError => e
      configuration.logger&.error("[InstagramConnect] host callback raised on replay: #{e.class}: #{e.message}")
    end
  end
end
