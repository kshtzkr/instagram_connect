# Production architecture

How the gem keeps data when something fails: a worker dies, a queue drops a job,
Meta's answer never arrives. Read this with
[PRODUCTION_OPERATIONS.md](PRODUCTION_OPERATIONS.md), which says what a host has
to run, and [SECURITY_HARDENING.md](SECURITY_HARDENING.md).

The database is the source of truth throughout. Nothing here depends on a job
queue remembering anything.

## Inbound: a webhook from Meta

```
POST /webhooks
  1. read at most webhook_max_bytes + 1 bytes of the body
  2. verify X-Hub-Signature-256 over exactly those bytes
  3. INSERT instagram_connect_webhook_receipts   (the raw body, committed)
  4. enqueue IngestJob("receipt_id" => id)       (a failure here is only logged)
  5. answer 200

IngestJob
  6. claim the receipt                            (one conditional UPDATE)
  7. for each event in the payload:
       INSERT instagram_connect_webhook_events    (unique on field + dedupe key)
       run the handler, mark the event processed, fire the host callback
  8. DELETE the receipt
```

Meta does not re-send a delivery it was told arrived, so step 5 must not happen
before step 3. If step 3 fails the request raises and Meta retries. If step 4
fails, or the job is lost afterwards, the receipt is still there and
`ReplayEventsJob` picks it up.

Two tables, two jobs:

| Table | Holds | Lives |
|---|---|---|
| `webhook_receipts` | One whole delivery, verbatim, encrypted when the host has Active Record Encryption | Until its events are on the ledger, then deleted |
| `webhook_events` | One row per event, with its payload, status and the row it produced | Permanently; this is the replay ledger |

### Claims

Every row that more than one worker can reach for is taken with a conditional
`UPDATE` and released by the same worker. A claim carries a timestamp; one older
than fifteen minutes belongs to a worker that died, and may be taken again.

| Row | Claim | Taken by |
|---|---|---|
| Receipt | `claimed_at` | `IngestJob`, `ReplayEventsJob` |
| Event | `claimed_at`, set when the event is banked | the dispatcher, `ReplayEventsJob` |
| Outbound message | `status` moving from `pending` to `sending` | `SendMessageJob` |

Duplicates are refused by unique indexes, not by checks in Ruby: an event on
`(field, dedupe_key)`, a message on `(account_id, ig_message_id)`, a comment on
`(account_id, comment_id)`, a send on `(account_id, ig_message_id)`.

### One bad event

An event the ledger cannot store (a change with no `field`, say) does not stop
the events after it. The dispatcher finishes the walk and raises afterwards, so
the receipt is kept. After five failed attempts a receipt is left alone and
stays, for `webhook_receipt_retention`, where an operator can read it.

### Host callbacks are at-most-once

`on_message`, `on_comment` and `on_postback` fire after the event is marked
processed, and only for the runner that won that transition. A callback can be
missed. It cannot fire twice for one event.

It is missed when:

- the worker dies between storing the row and firing the callback;
- the callback raises (the error is logged and counted, not retried);
- the event completes on replay after its row already existed, for example a
  comment that a sync had already imported and announced;
- the event is more than 24 hours old when replay completes it.

The message or comment is always stored. Only the trigger is skipped. Where the
gem cannot tell whether a callback already ran, it skips it: a missed automation
can be recovered from the tables, a second automated message to a customer
cannot be taken back. A host that needs a guaranteed trigger should poll the
tables rather than rely on the callback.

## Outbound: a reply to a customer

Meta's Send API has no idempotency key (none is documented on its messaging
page; checked 2026-12-26). When the HTTP answer to a send is lost, nothing in
that call can say whether the customer received the message. Meta does, however,
echo every message an account sends back over the webhook, and that echo is the
only proof.

```
SendMessageJob
  1. UPDATE status pending -> sending             (the claim)
  2. for the attachment, then each text part:
       INSERT instagram_connect_message_sends     (before the call)
       POST /me/messages
       record the outcome on that row
  3. UPDATE status -> sent
```

A message can take several sends: a photo and then its caption, or a reply split
into parts of at most 1000 bytes. Each has its own Meta id and its own echo, so
each has its own row.

### What a send's outcome means

| Outcome | What was proved | Message becomes |
|---|---|---|
| `sent` | Meta returned an id | continues, then `sent` |
| `error` | Meta refused the call | `failed`, with Meta's code |
| `not_sent` | The connection was never opened | `failed` / `network_error` |
| `unknown` | The request left and no answer came back | `failed` / `stalled` |
| none | The worker died mid-call | stays `sending` until `StaleSendsJob` |

Nothing in the gem sends a message again on its own. An `unknown` or outcome-less
send is resent only when an operator asks for it.

### Matching an echo to a send

An echo is tied to a send on one of two grounds, tried in this order:

1. The send row already carries the echo's Meta id.
2. Exactly one send fits on every count: this account, this conversation, no id
   yet and no proof it failed, the echo's own Meta timestamp inside the window in
   which that call could have been running (its start, plus the 30-second client
   timeout, with ten seconds of clock tolerance either side), and the echo's text
   equal to that part's text. For the attachment send, an echo with an attachment
   and no text.

If two sends fit (the same words sent twice within the window), the match is
ambiguous and is not made. The echo is stored as its own bubble, which is what
every version before 0.4 did with every such echo. An echo with no timestamp is
never matched this way.

A message whose every send carries a Meta id is marked `sent`. On an operator's
retry, the job skips any part an echo has since confirmed.

### Limits

- For a message of several parts that stalls midway, the parts not yet sent
  stay unsent until an operator retries. If the stalled part itself was
  delivered and its echo arrives, the retry resumes after it.
- The five message statuses are unchanged: `received`, `pending`, `sending`,
  `sent`, `failed`. The finer state is in `failure_reason` and in the send rows.

## Media

One class, `Media::SafeFetch`, downloads every file whose URL the gem did not
choose. It has two layers, described in
[SECURITY_HARDENING.md](SECURITY_HARDENING.md#media-downloads). Instagram's CDN
links expire and cannot be requested again, so a refused or failed download is
recorded on the attachment as `unavailable` with its reason, never left pending.
A network failure, including a name that does not resolve, is retried three
times first, because once this job gives up the file is gone.

## What the gem does not own

- **Scheduling.** It ships jobs and no scheduler.
- **Authentication and authorization.** It offers hooks; the host decides who is
  signed in and which accounts they may use.
- **The job queue.** It uses Active Job with one configurable queue name and
  arguments that are plain ids.
- **Encryption keys.** It declares attributes encrypted; the host holds the keys.
