# PhoenixKitSms

[![Elixir](https://img.shields.io/badge/Elixir-~%3E_1.18-4B275F)](https://elixir-lang.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

SMS module for [PhoenixKit](https://github.com/BeamLabEU/phoenix_kit): sends text
messages through a provider (Twilio first) that the site's administrator connects
under Settings → Integrations, keeps a log of every message, and works as a
notification channel next to e-mail, browser push and Telegram.

## Features

- **A send API**, `PhoenixKitSms.send/3`, with a dedup key, the host's own tags
  and a queue on the host's Oban.
- **The Twilio provider**: send, status callbacks with a signature check, and a
  connection test. The Auth Token stays in PhoenixKit's encrypted integration.
- **A log of every message** with filters, the provider's status reports and
  live status changes.
- **A notification channel**: a person confirms a number with a code, then ticks
  which notification types come by SMS.
- **Safe by default**: a fresh install sends nothing real (`log_only`), then an
  allowlist, then `live`.
- **Working hours and daily caps**: notifications outside the window are held
  and sent, or summarised, when it opens; limits per number and for the site.
- **Text rules**: international numbers, GSM-7 and UCS-2 length, at most four
  SMS parts.
- **Alerts** to chosen people when SMS stop going out.
- **Six languages**: English, Estonian, Russian, Ukrainian, German and French.
  Regional preferences such as `fr-CA` use the base language for message text.
  Links to the inbox and SMS settings keep the regional language when the site
  serves it separately.

## Requirements

| Dependency | Version |
|---|---|
| Elixir | `~> 1.18` |
| PhoenixKit | `>= 3.13.0 and < 4.0.0` |
| Phoenix LiveView | `~> 1.1` |
| Oban | the host's, through PhoenixKit (queue `sms`) |
| A Twilio account | Account SID, Auth Token and a sender number |

## Installation

Add the package to the host's `mix.exs`:

```elixir
{:phoenix_kit_sms, "~> 0.2.0"}
```

Run `mix deps.get`, then `mix phoenix_kit.update` in development. The updater
requires Igniter in the host app (`{:igniter, "~> 0.7", only: [:dev, :test]}`).
Apply the generated migration when prompted to create `phoenix_kit_sms_messages`
and `phoenix_kit_sms_events`. The updater also adds the `sms` queue to Oban.

Then:

1. Enable the module in Admin → Modules.
2. Add a Twilio connection under Settings → Integrations: Account SID, Auth
   Token, Sender and, for a trial account, the template.
3. Save the connection and press **Test Connection**.
4. Open Settings → SMS, select the connection and save. This step is also
   required to test number confirmation in `log_only` mode.

Nothing real is sent until you leave `log_only` mode (see "Test mode").
To receive delivery updates, set a public HTTPS `site_url` and make sure Twilio
can reach the callback shown in Settings → SMS. Keep the URL stable while
messages are in flight. Changing it can invalidate callback signatures.

### Upgrading from 0.1.0

Change the SMS requirement to `~> 0.2.0` and check that the host's
`phoenix_kit` requirement allows 3.13.0. Run
`mix deps.update phoenix_kit phoenix_kit_sms`, then `mix phoenix_kit.update`.
Core 3.13.0 adds migrations V240 and V241. SMS still uses its V1 tables.

### Oban setup

The module runs on the host's Oban, in the queue `sms`, plus two crons:

- `PhoenixKitSms.Workers.SweepWorker` every ten minutes (the safety net);
- `PhoenixKitSms.Workers.CleanupWorker` daily (retention).

`mix phoenix_kit.update` adds all three. By hand:

```elixir
config :my_app, Oban,
  repo: MyApp.Repo,
  queues: [sms: 5],
  plugins: [
    {Oban.Plugins.Cron,
     crontab: [
       {"*/10 * * * *", PhoenixKitSms.Workers.SweepWorker},
       {"17 3 * * *", PhoenixKitSms.Workers.CleanupWorker}
     ]}
  ]
```

Use the default Oban instance with the same repo as PhoenixKit. Without the
`sms` queue, ordinary messages wait and the scheduled workers cannot run.
Verification codes are sent synchronously. The queue's concurrency is a throughput
ceiling only; the daily caps are the module's own settings.

## Usage

Sending from the host's own code:

```elixir
{:ok, message} =
  PhoenixKitSms.send("+372 5555 1234", "Your order A-17 is ready for pickup",
    user_uuid: user.uuid,        # links the row to a person (needed for source: "notification")
    tags: %{order: "A-17"},      # the host's own references, kept on the row
    dedup_key: "order-ready:A-17" # a second send with the same key returns the first row
  )

message.status
#=> "queued" — or "held" (outside working hours, with respect_window: true),
#   "logged" (log_only mode), "blocked" (allowlist miss, held queue full)
```

- The number is international (`+372…` or `00372…`; spaces, dashes and
  round brackets are ignored). Omit the local trunk prefix `(0)`.
- The worker checks daily caps just before sending. A `queued` message can
  become `blocked` at that point.
- The text is cut to 480 characters and 4 SMS parts.
- Input errors include `:invalid_number`, `:empty_body`, `:invalid_body`,
  `:invalid_tags`, `:invalid_mask` and validation changesets, returned as
  `{:error, reason}`. A disabled module returns `{:error, :disabled}`. On
  `{:error, :settings_unreadable}` nothing was written and the caller can retry.
- Ordinary sends can join a host transaction. Call synchronous verification
  outside a transaction. It returns `{:error, :in_transaction}` from
  `PhoenixKitSms.send/3` if a caller could roll back the send record.
- In a host's test suite, Oban's `:inline` testing mode runs the send job
  inside the transaction that writes the row, where the job refuses to send:
  the row stays `queued`. Use `:manual` mode and run the job afterwards
  (`Oban.drain_queue/1` or `perform_job/2`).
- Options: `PhoenixKitSms.send/3`.
- A message's further progress (`sending`, `sent`, `delivered`, `failed`, …)
  is in the log, and is broadcast as `{:sms_status, uuid, status}` on
  `PhoenixKitSms.Messages.topic/0` of PhoenixKit's PubSub.

Notifications need no code: once a person confirms a number, every notification
type they tick for SMS goes out through the channel.

## Twilio trial accounts

A trial account does not send your own text: Twilio refuses it with error 572006
and takes only the name of one of its ready-made templates as the text. After that
refusal the module sends the message once more with the template chosen in the
connection (**Template for a trial account**, `sms_order_confirmation` by default).
The row keeps your text; the test send on the settings page and the row's details
in the log say that the template was sent instead and your own text was not
delivered (when the answer to that second request never came, they say it was
being sent, not that it was). A number confirmation code is never
replaced — a template cannot carry the code — so numbers cannot be confirmed on a
trial account in `allowlist` or `live` mode. A trial account also sends only to
numbers verified in Twilio (572005 means the verification was not finished). A
full account is not affected.

The template replaces **every** message except number confirmation codes: a
one-time code or link the application sends as an ordinary message
(`source: "api"`, the default) is replaced too on a trial account, and the row
still ends as sent.

## Settings

Stored under module `sms` (keys `sms_*`, read through `PhoenixKitSms.Config`):

| Key | Default |
|---|---|
| `sms_integration_uuid` | none — the connection that sends |
| `sms_mode` | `log_only` — `log_only`, `allowlist` or `live` |
| `sms_allowlist` | none — numbers allowed in `allowlist` mode |
| `sms_window_enabled`, `sms_window_days`, `sms_window_from`, `sms_window_to`, `sms_timezone` | on, Mon–Fri, 09:00–18:00, the site zone when it is an IANA name |
| `sms_limit_user_day`, `sms_limit_global_day` | 20, 200 per rolling 24 h |
| `sms_retention_days` | 90 (0 keeps everything). Cleanup keeps pending rows and recent sends until the rolling daily limit expires. |
| `sms_summary_threshold` | 2 |
| `sms_alert_watchers` | none — when empty or no chosen user is active, every active Owner is told |

When SMS stop going out (a daily limit is reached, there is no working connection,
or the provider's account refused a message), the watchers get an in-app
notification once a day for each kind, each in their own language. Deactivated
users are not told; when the list is empty or no chosen watcher is active, every
active Owner is. A watcher can switch the type "SMS sending problems" off in
their notification settings.

With no connection chosen at all, notification SMS stop before a log row is
written, so no alert is raised. For "SMS sending problems" pick in-app, e-mail or
Telegram, not SMS. A chosen watcher who loses the `sms` permission still gets the
alerts until unticked on the settings page.

The Auth Token lives in the integration (encrypted by PhoenixKit), never in a
module setting.

## Admin pages

Both are behind the `sms` permission (core mounts them from the tabs' `live_view`):

- **SMS** in the sidebar (`/admin/sms`): the log with filters (status, source,
  period, number, the recipient's e-mail), the details of a message with the
  provider's status reports, and live status changes. A table on a wide screen,
  cards on a narrow one.
- **Settings → SMS** (`/admin/settings/sms`): the connection (only providers that
  can send SMS), the mode and the allowed numbers, working hours, daily limits,
  how long the log is kept, the address the provider reports delivery to, who is
  told when SMS stop going out, and a test send. The Settings overview lists the
  page and its search finds these settings by name. Switching to `live` asks for a
  second, explicit click. Banners say what is wrong around the module: not in
  `live` mode, no working connection, the host's Oban does not run the `sms`
  queue, no time zone for the working hours.

## Routes and permissions

Every link goes through `PhoenixKitSms.Paths`, so the host's URL prefix and
locale are applied.

| Path | What | Who |
|---|---|---|
| `/admin/sms` | the log | the `sms` permission |
| `/admin/settings/sms` | the settings | the `sms` permission |
| `/profile/settings/sms` | a person's own number | the signed-in person |
| `POST /webhooks/sms/twilio/:integration_uuid?message=<message_uuid>` | Twilio's status callback | public, signed by Twilio |

The module has one permission, `sms`, granted in the roles and permissions
matrix like every other module's. It also adds one notification type, "SMS
sending problems" (`sms_alerts`).

### JavaScript and Content-Security-Policy

The module ships no JavaScript and renders no inline `<script>`, `<style>`,
`style="…"` attribute or event handler, so its pages work under a nonce-only
Content-Security-Policy with nothing to configure.

## Notification channel and the profile tab

`PhoenixKitSms.NotificationChannel` registers the channel `sms` through
`notification_channels/0`. A person receives SMS for a notification type only when
they have a **confirmed number** and tick the type for SMS in their notification
settings; confirming a number switches nothing on.

**SMS** in Profile Settings (`/profile/settings/sms`): the number (prefilled from
the profile's own phone when it is already a full international number), a
six-digit code sent to it (valid 10 minutes, five attempts, a few codes per hour),
the confirmed state with its date, and "remove the number". In test mode no
message leaves and the code is shown on the page. A number confirmed in test mode
asks to be confirmed again once the mode changes. When the provider reports that a
number cannot receive messages, the module switches the channel off for that
person and says why on the tab. The page works only on the signed-in account, never
in a borrowed session. The code is never written to a log, a job, an activity
entry or the message log. The module and the page write no number to the log
either, but Ecto prints every query with its bound parameters at the `:debug`
level, and the number is one of them (the module's own queries and core's writes to
the user's profile carry it): run production above `:debug`. Every attempt to send a
code that reaches the provider counts against the hourly and daily limits,
whether it was delivered or refused.

Codes are stored only as an HMAC keyed from the host's `secret_key_base`
(`config :phoenix_kit, :secret_key_base`, else the endpoint's); without a key of at
least 32 bytes the tab says confirmation is unavailable.

**Working hours.** A notification outside the working window is held, not dropped
(up to 50 held per person; more are blocked as `held_overflow`). One release job per
person sends them at the next opening of the window; when at least
`sms_summary_threshold` are waiting, one summary text with a link to the
notifications list goes instead, in the recipient's language. A number removed,
a mode changed or an account closed meanwhile is honoured at release time.

There is no inbound STOP handling: that a number replied STOP is learned from the
provider's error 21610 on the next send to it; for a message sent to a user, that
switches their SMS channel off.

One SMS goes out per notification and recipient, however often the delivery is
retried. The wording is the operator's, per notification type and language
(Settings → Notifications → Messages, with a preview and the count of SMS parts);
where nothing was written it is `{{title}}: {{text}} {{url}}`.

## Test mode

A fresh install sends nothing real: the mode is `log_only`, where a message is
logged and no provider is called. `allowlist` sends only to the listed numbers;
`live` sends to anyone. Switch modes only on a site where real messages are
meant to leave.

## Troubleshooting

Start with the banners on Settings → SMS: they name what is wrong around the
module. Then look at the message's row in the log: it says why in words.

| What you see | Why | What to do |
|---|---|---|
| Rows end as `logged` and nothing arrives | The mode is `log_only`, the default | Switch to `allowlist` or `live` (see "Test mode") |
| Rows end as `blocked`: "The number is not on the allowed list" | `allowlist` mode, and the number is not on the list | Add the number, or switch to `live` |
| Rows end as `blocked`: "Daily limit for this number reached" or "Daily limit for the site reached" | A daily cap was reached | Raise the limit on Settings → SMS, or wait: the caps roll over 24 hours |
| Rows end as `failed`: "No working connection" | No connection is chosen, or the chosen one does not work | Choose the connection on Settings → SMS and press **Test Connection** under Settings → Integrations |
| Rows stay `queued` | The worker may be waiting for a connection or the `sms` queue may be stopped | Check the selected connection and the queue. The worker retries a missing connection for up to an hour. |
| Rows stay `held` | The message waits for the working hours, or the window has no time zone | Check the working hours and the time zone on Settings → SMS |
| Rows stay `sent` and never become `delivered` | Twilio cannot reach the callback | Set a public HTTPS `site_url` and keep it stable (see "Installation") |
| Your text is replaced by a template | A Twilio trial account | See "Twilio trial accounts" |
| A person's SMS channel switched itself off | The provider reported that the number cannot receive messages | On their SMS tab the person removes the number and confirms it again, or enters another one |
| A row stays `queued` in the host's test suite | Oban's `:inline` testing mode | Use `:manual` and run the job afterwards (see "Usage") |

## Removing this module

Removing the dependency leaves the tables and their rows in place. The host
migration that `mix phoenix_kit.update` wrote drops both tables, with every
message, on `mix ecto.rollback` past it. To remove the data by hand, after
taking `:phoenix_kit_sms` out of `mix.exs`:

```sql
DROP TABLE phoenix_kit_sms_events;
DROP TABLE phoenix_kit_sms_messages;
```

The settings (`sms_*` keys in `phoenix_kit_settings`), the Twilio integration
and each person's channel config (`custom_fields["notification_channel:sms"]`)
belong to core and stay until removed there.

## Development

```bash
mix deps.get
mix test.setup   # once: creates phoenix_kit_sms_test
mix test         # never touches the network: Twilio is stubbed with Req.Test
PK_SMS_SKIP_DB=1 mix test  # unit tests only, without PostgreSQL
mix precommit    # format, compile --warnings-as-errors, gettext, unused deps, hex.audit, credo --strict, dialyzer, docs
```

Connection settings come from `PGHOST`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`
(defaults: `localhost`, `postgres`, `postgres`, `phoenix_kit_sms_test`).

For cross-repo work, export `PHOENIX_KIT_PATH=../phoenix_kit` to build against
a local core checkout. `mix.lock` pins core at the floor of its requirement;
update other deps with `PHOENIX_KIT_FLOOR=1 mix deps.update --all`.

See `AGENTS.md` for the architecture, the conventions and the landmines.

## License

MIT
