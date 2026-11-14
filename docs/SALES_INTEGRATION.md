# Kiosk sales integration

The kiosk sends sales directly to the backoffice; the local media server continues
to handle soft copies only. One accepted kiosk session has one UUID. The first
successful Classic or Keychain soft-copy upload with a ready QR, or the first
successful customer Flipbook printer submission, freezes one event. The event
contains the session UUID, one of `photostrip`, `photobox`, `keychain`, or
`flipbook`, the known price-version UUID, selected sheet/set quantity, and a UTC
millisecond timestamp. Repeated actions do not revise the event. Flipbook
currently submits one set. These events do not establish payment, QR scanning,
public URL reachability, or physical print completion.

## Station configuration

Add these settings to the ignored `.env` file before building the kiosk:

```dotenv
PHOTOCAFE_BACKOFFICE_URL=https://backoffice.example.com
PHOTOCAFE_KIOSK_API_KEY=<SCOPED_KIOSK_KEY>
```

Replace both placeholders with the backoffice origin and the separately
provisioned kiosk key.

- `PHOTOCAFE_BACKOFFICE_URL`: an HTTPS backoffice origin. HTTP is accepted only
  for `localhost`, `127.0.0.1`, or `::1` in development. Credentials, paths,
  queries, and fragments are rejected.
- `PHOTOCAFE_KIOSK_API_KEY`: a separately provisioned kiosk bearer key scoped to
  catalog reads and sales ingestion. Use the same kiosk identity when rotating
  the key.

Flutter bundles `.env` into the app, so anyone with access to the installed
application can extract the key. Restrict distribution and access to the kiosk,
and revoke and rotate a key if it is exposed. Keep a protected backup of the
provisioned key: the backoffice stores only its hash and cannot recover it.
Keep `.env` and real keys out of Git, documentation, and logs; never put
database credentials, Supabase secrets, or administrator credentials in the
kiosk. Rebuild and reinstall the app after changing bundled settings.

The launch process environment can optionally override either setting; an empty
override also takes precedence. Restart the app after changing an override. The
dedicated sales HTTP client does not log request headers or bodies, and rejects
redirects. It accesses only
`GET /api/kiosk/catalog` and `POST /api/ingest/sales`.

## Offline operation and diagnostics

The application-support `photocafe_sales` directory stores the last complete
catalog and pending immutable event files, without the API key, media, or QR
URLs. Catalog refresh replaces the eligible product list, including an empty
list; already queued events retain their original price-version IDs.

The worker loads the queue on startup and retries transient failures with
backoff. A 200 or 201 response must contain a valid `saleId` UUID before an event
is removed. The server handles a lost response by accepting an identical retry.
Authentication, conflict, validation, and malformed-acknowledgment failures
remain on disk for staff attention. Process locks prevent concurrent workers from
sending the same queue simultaneously.

If a product had no downloaded price at the qualifying action, its event is
saved as unresolved and is never silently assigned a later price. Staff must
reconcile it using an eventual authorized recovery procedure; that procedure
is not yet established. The Settings **Sales sync** panel shows connection
status, catalog details, pending, unpriced, and failed or unreadable counts,
and retained items needing review. **Refresh prices** requests a catalog
refresh; **Retry sales sync** requests another attempt for retained delivery
failures. A retry request does not mean delivery succeeded and does not price
unresolved events. Invalid or incomplete local files are preserved for staff
inspection; an incomplete failure marker also prevents automatic delivery of
its event. The pending count includes unpriced and retained-failure records.

The kiosk attempts the small local write before showing the QR or printer
feedback, but does not block customer operation on a sales outage or prolonged
disk write. A write error remains in memory and is reported in diagnostics;
memory-only data can be lost on process exit. A crash after the external upload
or printer command succeeds but before local persistence, disk failure, or
machine loss can still lose a reporting event. The queue is not a guarantee of
crash-perfect or physically completed sales.
