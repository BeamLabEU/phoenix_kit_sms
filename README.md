# PhoenixKitSms

SMS module for [PhoenixKit](https://github.com/BeamLabEU/phoenix_kit): sends text
messages through a provider (Twilio first) that the site's administrator connects
under Settings → Integrations, keeps a log of every message, and works as a
notification channel next to e-mail, browser push and Telegram.

The module has settings, the database tables, the Twilio provider (send, status
callbacks, signature check, connection test), the text rules (phone numbers, SMS
length, working hours), the send API with its workers, the admin pages, the
notification channel and each person's own SMS tab.

## Install

Add the package to the host's `mix.exs` (a Hex release is not published yet; until
then a `git:` dependency on the repository):

```elixir
{:phoenix_kit_sms, git: "https://github.com/BeamLabEU/phoenix_kit_sms.git"}
```

Run `mix phoenix_kit.update`: it generates and applies the module's migration
(two tables, `phoenix_kit_sms_messages` and `phoenix_kit_sms_events`) and adds
the `sms` queue to the host's Oban config. Enable the module in Admin → Modules,
then add a Twilio connection under Settings → Integrations (Account SID, Auth
Token, Sender and, for a trial account, the template) and press
**Test Connection**.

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
| `sms_retention_days` | 90 (0 keeps everything) |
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
  told when SMS stop going out, and a test send. Switching to `live` asks for a
  second, explicit click. Banners say what is wrong around the module: not in
  `live` mode, no working connection, the host's Oban does not run the `sms`
  queue, no time zone for the working hours.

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

Duplicate protection (one SMS per notification and recipient) and editable wording
need a PhoenixKit core that has them; on an older core the default wording
`{{title}}: {{text}} {{url}}` is used.

## Test mode

A fresh install sends nothing real: the mode is `log_only`, where a message is
logged and no provider is called. `allowlist` sends only to the listed numbers;
`live` sends to anyone. Switch modes only on a site where real messages are
meant to leave.

## Tests

The suite needs a PostgreSQL database named `phoenix_kit_sms_test` and never
touches the network: HTTP calls to Twilio are stubbed with `Req.Test`.
Connection settings come from `PGHOST`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`
(defaults: `localhost`, `postgres`, `postgres`, `phoenix_kit_sms_test`).
To build against a local core checkout, export `PHOENIX_KIT_PATH`.

## License

MIT
