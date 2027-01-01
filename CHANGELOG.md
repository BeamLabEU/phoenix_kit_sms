# Changelog

All notable changes to **PhoenixKitSms** are documented here. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this
project adheres to [Semantic Versioning](https://semver.org/).

## 0.2.1 - 2027-01-01

### Changed

- Requires `phoenix_kit` `>= 3.14.1 and < 4.0.0` (was `>= 3.13.0`). A host on an older core updates
  core together with this release.
- JSON goes through Elixir's built-in `JSON` instead of Jason.

### Added

- A notification type that is on by SMS by default (`channel_defaults: %{"sms" => true}`, on a
  core that has them) is sent without the person having switched it on. What they choose
  themselves still wins. On an older core nothing changes.

## 0.2.0 - 2026-12-20

### Upgrade

- Requires `phoenix_kit` `>= 3.13.0 and < 4.0.0`. When upgrading from SMS
  0.1.0, change the SMS requirement to `~> 0.2.0` and make sure the host's
  core requirement allows 3.13.0. Run `mix deps.update phoenix_kit phoenix_kit_sms`
  and then `mix phoenix_kit.update`. Moving from core 3.12.0 to 3.13.0
  applies core migrations V240 and V241. The SMS schema stays at V1.

### Added

- Ukrainian, German and French translations join English, Estonian and Russian.
  Every English catalogue entry now repeats the source text.

### Changed

- The README now covers the module's routes and permissions (including the
  Twilio status callback path), the Content-Security-Policy and
  troubleshooting.

### Fixed

- Confirmation codes, summary messages, editor notes and Twilio connection
  checks use the base language of regional locales such as `uk-UA` and `de_AT`.
- Summary and alert links respect the site's enabled regional languages.
  Long summaries now keep the inbox link whole or omit it if the link alone
  exceeds the SMS limits.
- **Test Connection** reports an inconclusive result when Twilio returns
  HTTP 200 without an account status. Only an active account passes the check.
- A link too long for an SMS is left out together with the brackets and
  separators around it, such as `({{url}})` or `: {{url}}`. A notification
  left with nothing else sends nothing; it used to send `...`.
- A link that appears twice in an overlong notification is no longer cut in
  the middle: the earlier copy is removed first.
- Phone numbers with a trunk prefix written as `( 0 )` are rejected like `(0)`.
- A blank Twilio message ID leaves the send outcome unknown. A pending or
  invalid segment count preserves the estimated count in the log.

## 0.1.0 - 2026-12-12

The first release. Requires `phoenix_kit` `>= 3.12.0 and < 4.0.0`. Run
`mix phoenix_kit.update` after installing: it applies the module's migration
(V1) and adds the `sms` queue to the host's Oban config.

### Added

- **Sending.** `PhoenixKitSms.send/3` writes a log row per message and hands it
  to Oban (queue `sms`).
  - One gate decides when the row is written and again right before the
    provider is called. It covers the mode (`log_only` by default, then
    `allowlist` and `live`), working hours in an IANA time zone, a daily cap
    per recipient number and a daily cap for the whole site.
  - The caps are enforced under advisory locks.
  - A message that may have left is never sent again: the row is marked
    `sending` before the request, and an unknown outcome is left to the status
    callback and the sweeper.
- **Twilio provider.**
  - Sending, and status callbacks with a signature check.
  - The connection check ("Test Connection"), and error codes in words.
  - On a trial account, a refused text (572006) is sent once more as the
    connection's trial template. This never happens for a confirmation code.
- **Connection** as a PhoenixKit integration (Settings → Integrations): Account
  SID, Auth Token (encrypted by core), sender and an optional trial template.
- **Admin pages** behind the `sms` permission.
  - The message log has filters, the details of a message with the provider's
    status reports, and live updates.
  - The settings page covers the connection, mode, allowed numbers, working
    hours, caps, retention, the callback address, alert watchers and a test
    send.
  - The Settings overview lists the settings page with a sentence, and its
    search finds the page's settings by name.
  - Going live asks for a second click.
- **Notification channel.** SMS next to e-mail, push and Telegram.
  - A person confirms a number with a six-digit code on their own SMS tab. The
    code is stored only as an HMAC; there are five attempts and per-person and
    per-number budgets.
  - One SMS goes out per notification and recipient, however often the
    delivery is retried.
  - The wording is editable per notification type and language under Settings →
    Notifications → Messages, with a preview and the count of SMS parts.
  - Messages outside working hours are held and released at the next opening,
    several as one summary.
  - A number the provider permanently refuses switches that person's channel
    off.
- **Alerts.** When SMS stop going out (a cap reached, no working connection,
  the provider's account refusing), the chosen watchers, or every Owner, get an
  in-app notification of type `sms_alerts` once a day per kind.
- **Data.**
  - Two tables, `phoenix_kit_sms_messages` and `phoenix_kit_sms_events`, from
    the module's own migration chain. They have an `expected_schema/0`
    manifest for `mix phoenix_kit.doctor` / `repair`.
  - Retention is 90 days by default.
  - A deleted user's messages are erased: held ones are deleted, and the rest
    lose number, text, tags and dedup key.
- **Translations:** en, et, ru.
