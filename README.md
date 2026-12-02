# PhoenixKitSms

SMS module for [PhoenixKit](https://github.com/BeamLabEU/phoenix_kit): sends text
messages through a provider (Twilio first) that the site's administrator connects
under Settings → Integrations, keeps a log of every message, and works as a
notification channel next to e-mail, browser push and Telegram.

This is the skeleton of the module: settings, the database tables, the Twilio
provider (send, status callbacks, signature check, connection test) and the text
rules (phone numbers, SMS length, working hours), the send API with its workers and
the admin pages. The notification channel is added on top of it.

## Install

Add the package to the host's `mix.exs` (a Hex release is not published yet; until
then a `git:` dependency on the repository):

```elixir
{:phoenix_kit_sms, git: "https://github.com/timujinne/phoenix_kit_sms.git"}
```

Run `mix phoenix_kit.update`: it generates and applies the module's migration
(two tables, `phoenix_kit_sms_messages` and `phoenix_kit_sms_events`) and adds
the `sms` queue to the host's Oban config. Enable the module in Admin → Modules,
then add a Twilio connection under Settings → Integrations (Account SID, Auth
Token, Sender) and press **Test Connection**.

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
  how long the log is kept, the address the provider reports delivery to, and a
  test send. Switching to `live` asks for a second, explicit click. Banners say
  what is wrong around the module: not in `live` mode, no working connection, the
  host's Oban does not run the `sms` queue, no time zone for the working hours.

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
