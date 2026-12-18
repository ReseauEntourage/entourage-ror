# Supervision (super admin)

Pages under `/super_admin/supervision/*` of the back-office (menu Superadmin > Supervision, which opens the synthesis), one per
source that can fail silently. The emails page (`/admin/super_admin/emails`, Mailjet) is the
model: a service reads the source of truth, summarizes it as ok / warning / error, and the
page shows the cause. Controller: `Admin::SupervisionController`; services: this folder.

**No page computes its analysis.** They are computed in the background (`Snapshot`, see "When is each indicator
computed?") and a page shows the last snapshot, with its time and the duration of its computation.

| Page | Service | Source | Cost |
|---|---|---|---|
| Synthèse | `Overview` | what is yellow or red on every other page, read from their snapshots (emails: their daily snapshot) | Redis only |
| SMS | `SmsDashboard` | `sms_deliveries` | id window, ~30 ms |
| Push | `PushDashboard` | `rpush_notifications` | partial index for the queue + index on `created_at` for the last 24 h (migration `AddCreatedAtIndexToRpushNotifications`, to build by hand on the production table), ~85 ms on 2M rows |
| OpenAI | `OpenaiDashboard` | `openai_requests`, `openai_assistants` | id window |
| Traductions | `TranslationsDashboard` | `translations`, recent `chat_messages`, Sidekiq queue, live probe (button) | 300 rows + 1000 ids |
| Salesforce | `SalesforceDashboard` | `salesforce_sync_failures` (written by `SalesforceJob`) | tiny table |
| Activité | `ActivityDashboard` | `users` (id window), `chat_messages`, `entourages` (created_at indexes) | ~260 ms on 1.5M messages |
| Temps de réponse | `RequestsDashboard` | counters of `RequestTimings` in Redis | Redis only |
| Base de données | `DatabaseDashboard` | `pg_stat_*` views, `pg_stat_statements` | system views only |
| Historique | `History` | `supervision_measures` (per day) and `supervision_hourly_measures` (per hour, 30 days) | a few hundred rows |

## Rules every page follows

- **Read only, bounded.** Everything runs in `Guard` (own `statement_timeout` of 30 s: the app default, 2 s, is too short for an analysis, but an analysis must not hold a connection long on the production database). The analyses run in the background only: in a web request, Rack::Timeout stops everything at 5 s in production.
- **No full scan of a big table.** `sms_deliveries`, `users`... have no index on `created_at`: `IdWindow` finds the first id of a time window by a binary search on the primary key (~25 lookups), then the analysis is restricted to `id BETWEEN first AND last`. Check a new query with `EXPLAIN (ANALYZE, BUFFERS)` before adding it.
- **No personal data.** Counts and causes only: no phone number, no email, no user id (except the record ids in the Salesforce failures list, which links to the back-office). Query texts from `pg_stat_activity` are masked (`?`).
- **Failures are explained, not hidden.** A source that can not be read says so on its page, other checks keep working.

## Things to know

- **SMS "Ok"** = accepted by the provider, not received by the handset.
- **Push**: Rpush runs embedded in the Sidekiq worker; a notification waiting for more than 15 minutes means it does not run. Invalid device tokens (BadDeviceToken, Unregistered...) are shown but do not turn the page red.
- **Translations**: the service is a scraped web page and swallows its failures, which are stored as empty translations (`Translation.text_presence`). The page reads those, and the button "Tester le service" sends one request ("Bonjour", fr → en).
- **Salesforce**: `SalesforceJob` never retries; `SalesforceSyncFailure` keeps the last failure of each record and is emptied record by record as they synchronize again. It also keeps what was not sent on purpose but must be seen (`SalesforceServices::SyncSkipped`: a registration whose Campaign was deleted in Salesforce), without failing the job. Only failures since the table exists are known.
- **Temps de réponse**: measured in the app (`RequestTimings`, subscribed to `process_action.action_controller`). Counts are added in memory and sent to Redis every 10 s by a background thread with its own connection (timeout 1 s): a request never waits for Redis. Percentiles are bucket upper bounds ("p95 ≤ 300 ms"). `DISABLE_REQUEST_TIMINGS=true` switches the measure off. About 300 KB per day in Redis.
- **Activité**: sessions are not counted (`session_histories` has no index on its date; an index would be needed).
- **Base de données**: `pg_stat_*` counters are cumulative since the last statistics reset. The slowest queries need the `pg_stat_statements` extension (`CREATE EXTENSION IF NOT EXISTS pg_stat_statements`); without it the page says so.

## Emails

The emails page is a daily snapshot because its source is a slow external API (5 to 10 s). It tracks the campaigns
of the registry `MailCampaigns` (`app/services/mail_campaigns.rb`), and only them: each has a row (even one that never
sent), flagged *silencieux* when it sent nothing for longer than its `silence_after`, and the retired campaigns are
ignored. A campaign that Mailjet receives but that is in neither list is shown apart for 30 days after its last send.
Adding an email to the code means adding its entry to the registry: `spec/services/mail_campaigns_spec.rb` fails
otherwise. The `silence_after` values are guesses to adjust (the quiet periods seen in normal operation, with a margin).

## When is each indicator computed?

Never while a page is open. Until December 2026 every page computed its analysis when opened, and the synthesis
computed all of them in turn: on the production database their sum is longer than the request timeout
(Rack::Timeout, 5 s), so the synthesis failed every time, before its result could be stored.

`Snapshot` now keeps one snapshot per analysis in Redis (`supervision:snapshot:v1:<key>`, Marshal, 7 days):

| Analyses | Cadence (`Snapshot::DASHBOARDS`) | Why |
|---|---|---|
| SMS, Push, OpenAI, Traductions, Salesforce, Base de données | hourly (due after 50 min, stale after 3 h) | read "now": a stuck queue, a failing provider, a lock |
| Activité | daily (first run after midnight, stale after 26 h) | compares yesterday with the 4 previous weeks |
| Emails | daily, their own snapshot (`rake mailjet_dashboard:refresh_dashboard`) | slow external API (5 to 10 s) |
| Temps de réponse | read when the page is opened | Redis only, no database query |

Who computes:

- `rake supervision:refresh_overview` (Heroku Scheduler, **every hour**) computes, one after the other, the analyses that
  are due (all of them with `FORCE=1`), logs one line per analysis (`type=supervision.computed source=sms result=ok ms=85`),
  then builds the synthesis, logs one line per issue (`type=supervision.issue`) and sends the Slack alert (see below).
  It runs in a one-off dyno: no request timeout.
- `SupervisionRefreshJob` (Sidekiq, queue `default`, no retry) computes one analysis: when a page is opened and its
  snapshot is missing or due, and when "Recalculer" (one page) or "Tout recalculer" (synthesis) is clicked. A computation is
  asked for once at most (`supervision:snapshot:pending:v1:<key>`, 10 minutes); the page shows the snapshot it has, says that a
  computation is running and reloads itself every 5 s until it is there. After 2 minutes it says that the job did not run
  (Sidekiq workers down?).

A computation that fails keeps the previous result (shown with its date) and records why. The synthesis reports as a yellow
issue a source whose last computation failed ("Analyse impossible", which the Slack alert counts), whose snapshot is missing
("Pas encore de relevé") or too old ("Relevé ancien": the scheduled task does not run). Its table "Relevés" gives the time and
the duration of each analysis: the first place to look when one of them gets slow.

A snapshot written by another version of the code (a `Result` whose members changed) can not be read: it is treated as missing
and computed again.

## History: how each indicator evolves

A snapshot tells the state "now" (the share of the reads served from memory, the failed pushes, what Salesforce still
misses...). `History` keeps **one number per indicator and per day** (Paris time) in the table `supervision_measures`, so
that a page can compare a day with the previous ones, and **one per hour** in `supervision_hourly_measures` for the
indicators that mean something hour by hour. Every page ends with a section "Évolution" (by day: a 30-day line and the
values of the last 14 days; by hour, with `?historique=heure`: a 72-hour line per indicator, its last, lowest and highest
value, and the values hour by hour), and the tab "Historique" gathers all of them.

Who writes: `Snapshot.compute`, after every analysis that succeeded (so hourly, daily for the activity); the scheduled task
for the response times (from the hourly counters of `RequestTimings`, yesterday and today); `MailjetDashboardService`
for the emails (when it computes a new snapshot). Writing never raises and never fails an analysis.

What is kept for a day depends on the indicator, and its label says it (`History::METRICS`, the registry of the
indicators):

| Kind | Examples | Value of the day |
|---|---|---|
| about a whole day | SMS sent, sign-ups, requests of the API | the count of that day (today's still grows) |
| a window that ends now, or a state | pushes of the last 24 h, OpenAI over 7 days, records not synchronized, size of the database | the value of the last computation of the day |
| a peak | queues, database connections | the highest value of the computations of the day |
| from a PostgreSQL counter | cache hit "sur la journée", transactions, deadlocks, temporary files | difference with the last computation of the day before (nothing when that day has no measure, or after a reset of the statistics) |

The cache hit ratio of the "Base de données" page is cumulative since the last reset of the statistics: it hardly moves
from one day to the next. The history keeps it, and also the ratio **of the day** and **of the hour**, from the raw
counters (kept as hidden indicators).

**By hour** (`Metric#period` `:hour` or `:both`): only the states and peaks (queues of push and translations, connections,
what Salesforce still misses), the PostgreSQL counters (cache hit of the hour, transactions per hour, deadlocks and
temporary files since the previous computation) and the response times (each of the last 48 hours, from the counters of
`RequestTimings`). An indicator over a window of 24 hours or more (failed pushes, OpenAI over 7 days, the last
translations...) would only be a moving average hour by hour, and the activity, the SMS and the emails are counted by day:
they stay by day. An hour holds the last computation made in it (the highest for a peak). The computations are not exactly
on the hour (opening a page or "Recalculer" adds some, a page opened late can move the next one to the following hour): an
hour can stay empty. A counter is compared with the last computation of an earlier hour made 20 minutes to 3 hours before,
and the transactions are brought back to one hour.

Volume: about 60 rows a day kept for good, about 600 rows a day (`supervision_hourly_measures`) deleted after
30 days by `History.purge`, at the end of `rake supervision:refresh_overview`. Adding an indicator: an entry in
`History::METRICS` and its value in the `<source>_values` method of `History` (and `<source>_hourly_values` when its hourly
value is not simply the one of the current computation).

## Slack alert

`rake supervision:refresh_overview` ends with `Supervision::SlackAlert`, which compares the new synthesis with the
previous run (kept in Redis, `supervision:alert:state:v1`) and posts only on a change, so that the channel stays readable:

- a **red** indicator that was not red at the previous run: a message at once; the same for a source whose analysis
  fails 3 runs in a row (one failed run is noise, but "no analysis" must never look like "all is well");
- one of those that is not red any more: a short "resolved" message;
- **once a day** (first run from 9:00, Paris), the recap of everything still open, yellow included, or a green check;
  yellow indicators wait for it.

A message carries the label of the indicator and a link to its page, no detail (it can hold a provider's error
text) and never personal data. It is posted by `SlackServices::SupervisionAlert`, to the webhook of the
`SLACK_SUPERVISION` variable (`{"url": "...", "channel": "..."}` as the other Slack variables, see `.env.dist`). A webhook
posts to one channel, so it is a dedicated one: do not reuse `SLACK_SIGNAL` (moderation), `SLACK_WEBHOOKS` (stack
traces) or `SLACK_WEBHOOK_URL` (SMS sent by the Slack provider, exports). Without the variable nothing is sent and nothing is
remembered (the first run after setting it tells what is red). If Slack can not be reached, the state is kept as it was and
the next run tries again.

Scheduling (Heroku Scheduler, every hour): `bundle exec rake supervision:refresh_overview`. The task must run on an app that
shares its Redis with the back-office (the snapshots are read there).
