# PhoenixKitSms 0.1.0 prepublication review

Reviewed on 2026-12-12 by Claude (Fable 5.2). The candidate was `c572990`: my own `7cb598f` (the core floor at 3.12.0) with Codex's `5d260e9` and Mistral Vibe's `f7bce3f` on top. I read every change the two made to `lib/` and checked what they lean on in core 3.12.0. Two small fixes are committed with this review.

## Verdict

I agree with both sets of fixes. Nothing blocks the release.

## What I checked in the other reviews' fixes

- **Core 3.12.0 has what they call.** `Settings.fetch_setting_cached/1` answers `{:ok, nil}` for a setting never written, so `Config.fetch_retention_days/0` falls to the 90-day default on a fresh install and cleanup still runs. `history: false` is refused by core together with `actor_uuid:` or `source: "settings"`, which is why the allowlist write drops both.
- **Twilio's create response carries `error_code` as an integer.** `with_error_code/2` turns it into a string before it reaches the `error_code` column.
- **The send job's transaction check** (`SendWorker.run/2`). Under real Oban a job never runs inside a caller's transaction, so the check costs nothing in production. See the finding below for the one place it shows.
- **Lock order.** The send step now takes `pk_sms_held:<user>` after the row's `FOR UPDATE`. Creation takes it before inserting a row nobody else can lock yet, and the release worker does not take it, so no two paths take the pair in opposite order.
- **Counting and cleanup.** A row that waited more than a day is counted from its attempt (`sending` by `updated_at`, an unknown outcome by `failed_at`, the rest by the first `sent_at`), and cleanup keeps the same rows for the same day.
- **The profile page.** `Verification` loads the account itself before every operation, so handing it `%{uuid: …}` is enough; the session is rechecked on every event that is not an impersonated one.
- **The settings form.** The window is cross-checked on what will be stored (the current settings with the operator's changes on top), and the mode is written first when it stops paid sending and last when it starts it.

## Findings

- **IMPROVEMENT - LOW, fixed.** `verification_not_sync` is a code the module writes itself (a confirmation row whose synchronous send was interrupted; the sweeper now ends such rows with it). The log showed it as "Provider error verification_not_sync". It has its own words now, in en, et and ru, and `trial_account_test.exs` fails on any code the module writes that falls through to the provider wording.
- **DOCS, fixed.** With Oban's `:inline` testing mode in a host's test suite, the send job runs inside the transaction that writes the row, where it now refuses to send: `send/3` answers `{:ok, row}` and the row stays `queued` (probed: no HTTP request, no raise). Before `5d260e9` the job sent from inside that transaction. Production is not affected. The README says to use `:manual` mode and run the job afterwards.

## Verification

| Check | Result |
| --- | --- |
| `mix test` (PostgreSQL) | 873 passed, 0 failures (872 before this review's test) |
| `PK_SMS_SKIP_DB=1 mix test` | 170 passed, 703 excluded |
| `mix precommit` | Passed |
| `mix docs --warnings-as-errors` | Passed |

Elixir 1.19.6, OTP 28, PhoenixKit 3.12.0 from Hex. Twilio was stubbed throughout; no real SMS was sent.
