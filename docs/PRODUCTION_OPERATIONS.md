# Production operations

What a host has to run, and what to do when something is stuck.

## The scheduling contract

The gem ships jobs. It does not schedule them, and it does not assume the host
does. Recovery in particular only happens if these run:

| Job | Run it | What stops if you do not |
|---|---|---|
| `InstagramConnect::ReplayEventsJob` | every 5 minutes | A webhook that was acknowledged but whose job was lost is never processed. Failed events are never retried. |
| `InstagramConnect::StaleSendsJob` | every 10 minutes | A message whose worker died stays `sending`, with no error and nothing to retry. |
| `InstagramConnect::RefreshTokensJob` | daily | Instagram Login tokens expire after 60 days. |
| `InstagramConnect::AccountReadinessJob` | hourly | A dropped Page subscription or a rotated token is not noticed. |

`ReplayEventsJob` and `StaleSendsJob` are safe to run from several processes at
once: every row they take, they take with a conditional update. The other two
were not changed in 0.4 and are not guarded against overlapping runs; schedule
each from one place. All four can be run by hand at any time:
`InstagramConnect::ReplayEventsJob.perform_now`.

`ReplayEventsJob` takes the same arguments it always did: `field:`, `since:`,
`limit:` (default 500), `config:`.

### Examples

Solid Queue, `config/recurring.yml`:

```yaml
production:
  instagram_replay_events:
    class: InstagramConnect::ReplayEventsJob
    schedule: every 5 minutes
  instagram_stale_sends:
    class: InstagramConnect::StaleSendsJob
    schedule: every 10 minutes
  instagram_refresh_tokens:
    class: InstagramConnect::RefreshTokensJob
    schedule: every day at 3am
  instagram_account_readiness:
    class: InstagramConnect::AccountReadinessJob
    schedule: every hour
```

sidekiq-cron:

```ruby
Sidekiq::Cron::Job.create(name: "instagram replay", cron: "*/5 * * * *",
                          class: "InstagramConnect::ReplayEventsJob")
```

GoodJob:

```ruby
config.good_job.cron = {
  instagram_replay: { cron: "*/5 * * * *", class: "InstagramConnect::ReplayEventsJob" }
}
```

Plain cron, with no job backend involved at all:

```
*/5 * * * * cd /app && bin/rails runner 'InstagramConnect::ReplayEventsJob.perform_now'
```

### The queue

Every job goes on one queue, `config.queue_name`, which is `:default` unless you
change it. Your workers have to serve that queue.

## Knowing whether recovery is running

```ruby
InstagramConnect.recovery_status
# => { overdue_receipts: 0, oldest_overdue_receipt_at: nil, dead_receipts: 0,
#      failed_events: 2, stale_sends: 0 }
```

| Key | Meaning | Healthy |
|---|---|---|
| `overdue_receipts` | Acknowledged webhooks waiting on `ReplayEventsJob` | 0, or briefly above it |
| `oldest_overdue_receipt_at` | When the oldest of those arrived | nil |
| `dead_receipts` | Webhooks that failed five attempts | 0 |
| `failed_events` | Events whose handler raised | low and not growing |
| `stale_sends` | Messages abandoned mid-send | 0 after `StaleSendsJob` |

`overdue_receipts` that keeps growing means `ReplayEventsJob` is not being run.
Wire these numbers into whatever alerting you have; the gem does not alert.

`InstagramConnect::Doctor.production` returns the same picture as a list of
checks, and `bundle exec instagram_connect doctor` prints the ones that need no
database.

## Runbooks

### A webhook was acknowledged but nothing appeared

1. `InstagramConnect::WebhookReceipt.overdue.count`. If it is above zero, the
   job was lost; run `ReplayEventsJob.perform_now`.
2. `InstagramConnect::WebhookReceipt.dead`. These failed five times. Each has
   `last_error`, the class of the exception.
3. Fix the cause, then `receipt.requeue!` and run the replay job.

A receipt is deleted only after its events are on the ledger. It is never
deleted because it failed.

### Dead receipts and retention

A dead receipt is kept for `config.webhook_receipt_retention` (30 days by
default; `nil` keeps it for ever) and then purged by the next recovery run. It
holds the raw webhook, message text included, so this is a data-retention
setting as much as an operational one.

Only dead receipts are purged. One that has simply waited, because the recovery
job was not running, is never removed for its age: it is processed whenever
recovery next runs, with callbacks off if it is more than a day old.

### Failed events

```ruby
InstagramConnect::WebhookEvent.where(status: "failed").order(:id).last(20)
  .map { |e| [ e.id, e.field, e.attempts, e.error_class, e.error_message ] }
```

`ReplayEventsJob` retries them, least-attempted first, so one that keeps failing
does not block the rest. There is no cap on attempts; an event that can never
succeed is retried, at the back of the line, on every run. To replay one field
only: `ReplayEventsJob.perform_now(field: "comments")`.

Events with status `unhandled` belong to a field the gem has no handler for, or
to an account that is not connected. They are kept and left alone.

### A message is stuck on `sending`

`StaleSendsJob` marks it `failed` with `failure_reason` `"stalled"` once it has
made no progress for ten minutes. It never sends anything.

### A message says `stalled`

The request left and no answer came back, or the worker died mid-call. Meta may
have delivered it.

1. Look at the thread on Instagram.
2. If the customer has it, do nothing: when Meta's echo arrives the message is
   marked `sent` on its own. `message.sends` shows what is known about each part.
3. If the customer does not have it, retry: set `status` back to `pending` and
   enqueue `SendMessageJob`. Parts an echo has confirmed are skipped.

A message that says `network_error` never reached Meta and is safe to retry.

### An account needs reconnecting

`account.readiness_error` says why, and `account.needs_reconnect` is set when no
Page token could be obtained. A token that cannot be decrypted with the current
keys shows as "Stored access token cannot be decrypted". Send the operator
through `/oauth/start` again; reconnecting writes fresh tokens.

### The queue is down

Webhooks are still accepted: the receipt is written to the database, the
enqueue fails, the failure is logged as `receipt=<id> stored but not enqueued`,
and Meta gets its 200. When the queue is back, `ReplayEventsJob` processes
everything that waited. Nothing needs replaying by hand.

If the database is down, the webhook request fails and Meta retries it.

### Encryption keys

Tokens and stored webhooks are encrypted with Active Record Encryption. To
rotate keys, add the new ones and keep the old ones under `previous`, as the
Rails guide describes; for stored webhooks the same can be done per attribute
through `config.webhook_receipt_encryption_options = { previous: [...] }`.

Receipts are short-lived, so rotating matters mostly for tokens. If a token can
no longer be decrypted, reconnect the account.

Check that a credentials file has one `active_record_encryption` block. YAML
does not complain about a second one; the last simply wins, and everything
encrypted under the first becomes unreadable.

### Meta changed a permission or a version

`AccountReadinessJob` records what Meta refused in `account.readiness_error`.
Graph API versions expire: set `config.graph_version` deliberately and review it
when Meta publishes a new one. See the note on the default version in
[PRODUCTION_READINESS_AUDIT.md](PRODUCTION_READINESS_AUDIT.md).

### Which hosts inbound media comes from

Before turning on `config.media_allowed_hosts`, find out what your account
actually receives:

```ruby
InstagramConnect::MessageAttachment.where.not(source_url: nil).pluck(:source_url)
  .map { |url| URI(url).host rescue nil }.tally
```

Set the list from that. A host missing from it means its files are recorded as
`unavailable`, and Instagram's links cannot be fetched again later.

### The web server's own body limit

The gem reads at most `webhook_max_bytes + 1` bytes of a webhook body. A web
server in front of it may still buffer a larger body to disk before the
application sees the request. Set its limit too (`client_max_body_size` in
nginx, for example).
