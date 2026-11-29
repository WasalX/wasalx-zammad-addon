## Customer-service window

Direct tickets show the time left in the customer-service window in the ticket
sidebar. The platform's ticket context supplies `service_window_expires_at` as
a UTC ISO 8601 instant, and the sidebar shows it in the agent's time zone. Once
the window has closed, the desktop composer blocks public WhatsApp free text
and says to send an approved template. Internal notes stay available. When the
expiry is missing or unreadable, the sidebar shows nothing and sending is not
blocked. `useWasalxServiceWindow.ts` holds the window state.

## Portal article previews

Article listings show up to 50,000 Unicode codepoints of each body and stop at a
complete grapheme. Full article reads resume at the preview's actual codepoint
length and use the full body's digest to check for changes.

## Portal attachments

For portal notes and email with only attachments, preview and the saved article
use the "Attachment" label in the workspace's default language. A WasalX group
message can carry attachments with an empty caption.

## Email routing retries

Set `WASALX_ROUTING_RETRY_ATTEMPTS` and `WASALX_ROUTING_RETRY_WAIT_SECONDS` in
the Zammad job worker environment and restart the worker after changing either
setting. Both accept positive integers. The attempt limit includes the first run.
The base wait grows with the square of the failed attempt number. See the
[routing job](zammad-package/app/jobs/wasalx_ticket_routing_job.rb) for the cap and defaults.

When routing or its acknowledgement exhausts its attempts, the worker logs
the job, ticket, and source article IDs and records the terminal failure on
the ticket when the source still matches. The internal note uses Arabic when
Zammad's default language is Arabic, and English otherwise. Use the WasalX
action to replay it after resolving the failure.

### Send an approved WhatsApp template

On a direct WhatsApp ticket assigned to an agent, select **Send WhatsApp template**
beside the closed-window message in the public reply composer. On mobile, the
same action is in the ticket's WasalX operations. Choose an approved template,
review its body and fill its parameters. Use **Track template delivery** in the
ticket's WasalX panel to check that send after closing the dialog or reloading
the tab. If queueing cannot be confirmed, you can change the template or its
values and try again. The retry uses the original request identifier. If that
request already queued a delivery, the dialog shows its status and tells you
that your changes were not sent. The browser keeps only the recovery
identifiers. Use **Send another template** when the prior send has settled.

If the dialog says payment responsibility is required, ask your workspace
administrator to set it for the Meta account before sending a template.

Template requests hold the Zammad ticket row lock through the platform call
to keep the authorized ticket target stable. The package HTTP client uses a
5-second connect timeout and a 15-second timeout per read. These are phase
timeouts. Native updates to the same ticket wait for the lock to release.

## Legacy session guards

WebSocket and long-polling session events must supply a client ID, including
before sign-in. The add-on also guards direct event senders when the native
event base exposes one.

## Service catalog calendars

`GET /api/v1/wasalx/service/catalog` returns the stored Zammad schedule for
each entry in `calendars`. The existing WasalX runtime service token can read
the catalog.

- `business_hours` is an object keyed by weekday (`mon` through `sun`). Each
  configured day has an `active` boolean and `timeframes`, an array of
  `["HH:MM", "HH:MM"]` start and end pairs in the calendar's `timezone`.
  Zammad stores end of day as `23:59` and treats it as midnight at the end of
  that day. Inactive weekdays can still contain timeframes.
- `public_holidays` is an object keyed by local date (`YYYY-MM-DD`). Entries
  carry `active` and can include `summary`, `removed`, and `feed` metadata.
  A holiday closes the calendar for that date when `active` is true and
  `removed` is absent or false. A calendar without holidays returns `{}`.

## Rebuild retained packages

Run `node historical-source/rebuild.mjs <output-directory>` from a Git clone
with the source revision identified by the [rebuild script](historical-source/rebuild.mjs)
available locally. The script rebuilds the retained packages from that revision
and verifies their original hashes.
