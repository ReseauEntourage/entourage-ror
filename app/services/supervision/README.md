# Supervision (super admin)

Pages under `/super_admin/supervision/*` of the back-office (menu Superadmin > Supervision, which opens the synthesis), one per
source that can fail silently. The emails page (`/admin/super_admin/emails`, Mailjet) is the
model: a service reads the source of truth, summarizes it as ok / warning / error, and the
page shows the cause. Controller: `Admin::SupervisionController`; services: this folder.

| Page | Service | Source | Cost |
|---|---|---|---|
| Synthèse | `Overview` | what is yellow or red on every other page (emails: their daily snapshot) | sum of the pages, kept 5 minutes in Redis |
| SMS | `SmsDashboard` | `sms_deliveries` | id window, ~30 ms |
| Push | `PushDashboard` | `rpush_notifications` | partial index for the queue + id window capped at 100k rows, ~90 ms on 1.5M rows |
| OpenAI | `OpenaiDashboard` | `openai_requests`, `openai_assistants` | id window |
| Traductions | `TranslationsDashboard` | `translations`, recent `chat_messages`, Sidekiq queue, live probe (button) | 300 rows + 1000 ids |
| Salesforce | `SalesforceDashboard` | `salesforce_sync_failures` (written by `SalesforceJob`) | tiny table |
| Activité | `ActivityDashboard` | `users` (id window), `chat_messages`, `entourages` (created_at indexes) | ~260 ms on 1.5M messages |
| Temps de réponse | `RequestsDashboard` | counters of `RequestTimings` in Redis | Redis only |
| Base de données | `DatabaseDashboard` | `pg_stat_*` views, `pg_stat_statements` | system views only |

## Rules every page follows

- **Read only, bounded.** Everything runs in `Guard` (own `statement_timeout` of 8 s: the app default, 2 s, is too short for an analysis, but an analysis must not hold a connection long on the production database).
- **No full scan of a big table.** `rpush_notifications`, `sms_deliveries`, `users`... have no index on `created_at`: `IdWindow` finds the first id of a time window by a binary search on the primary key (~25 lookups), then the analysis is restricted to `id BETWEEN first AND last`. Check a new query with `EXPLAIN (ANALYZE, BUFFERS)` before adding it.
- **No personal data.** Counts and causes only: no phone number, no email, no user id (except the record ids in the Salesforce failures list, which links to the back-office). Query texts from `pg_stat_activity` are masked (`?`).
- **Failures are explained, not hidden.** A source that can not be read says so on its page, other checks keep working.

## Things to know

- **SMS "Ok"** = accepted by the provider, not received by the handset.
- **Push**: Rpush runs embedded in the Sidekiq worker; a notification waiting for more than 15 minutes means it does not run. Invalid device tokens (BadDeviceToken, Unregistered...) are shown but do not turn the page red.
- **Translations**: the service is a scraped web page and swallows its failures, which are stored as empty translations (`Translation.text_presence`). The page reads those, and the button "Tester le service" sends one request ("Bonjour", fr → en).
- **Salesforce**: `SalesforceJob` never retries; `SalesforceSyncFailure` keeps the last failure of each record and is emptied record by record as they synchronize again. Only failures since the table exists are known.
- **Temps de réponse**: measured in the app (`RequestTimings`, subscribed to `process_action.action_controller`). Counts are added in memory and sent to Redis every 10 s by a background thread with its own connection (timeout 1 s): a request never waits for Redis. Percentiles are bucket upper bounds ("p95 ≤ 300 ms"). `DISABLE_REQUEST_TIMINGS=true` switches the measure off. About 300 KB per day in Redis.
- **Activité**: sessions are not counted (`session_histories` has no index on its date; an index would be needed).
- **Base de données**: `pg_stat_*` counters are cumulative since the last statistics reset. The slowest queries need the `pg_stat_statements` extension (`CREATE EXTENSION IF NOT EXISTS pg_stat_statements`); without it the page says so.

## When is each indicator computed?

The emails page is a daily snapshot because its source is a slow external API (5 to 10 s). The other
indicators read the database in a few tens of milliseconds, and most are only useful "now": a stuck
push queue, a lock, a long query, a failing provider. A daily snapshot would hide for hours a problem
that appeared, or show one that is already solved. So:

- the pages are computed when opened (bounded queries, see above);
- the synthesis is computed when opened too, but kept 5 minutes in Redis (`Overview::CACHE_TTL`), so that
  opening it costs nothing even when the database is struggling, and recomputed by `rake supervision:refresh_overview`
  (to be scheduled every 10 minutes, it also logs one line per issue, `type=supervision.issue`, for the alerts);
- what moves slowly (sequences, transaction age, dead tuples, unused indexes, table sizes, yesterday's activity)
  would be fine daily, but computing it with the rest costs nothing worth saving.
