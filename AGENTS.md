# AGENTS.md

Guidance for AI agents working on `phoenix_kit_sms`.

## Overview

The SMS module for PhoenixKit. It sends text messages through a provider the
site's administrator connects under Settings → Integrations (Twilio is the only
real provider). It keeps a log of every message, and it is one more notification
channel next to e-mail, browser push and Telegram: a person confirms a number
with a code, then ticks which notification types come by SMS.

- **Depends on:**
  - `phoenix_kit` `>= 3.13.0 and < 4.0.0` (Hex);
  - `phoenix_live_view` `~> 1.1`;
  - `req` `~> 0.5` (the provider's HTTP client; no vendor SDK);
  - `gettext` `~> 1.0` (the module's own backend).

  Oban comes with core and is not declared here. There are no sibling
  `phoenix_kit_*` deps.
- **Consumed by:** no package depends on it. At runtime core discovers it
  through the `PhoenixKit.Module` callbacks: tabs, the notification channel,
  the notification type `sms_alerts`, the integration provider, the route
  module, the Oban queue and crons, the migration chain, `expected_schema/0`
  and `before_user_delete/1`.
- **Admin surface:**
  - `/admin/sms`, the log: sidebar tab `:admin_sms`, `:admin_modules` group,
    priority 651;
  - `/admin/settings/sms`, the settings: tab `:admin_settings_sms`, priority
    936.

  Both are behind the `sms` permission, and core mounts them from each tab's
  `live_view:`.
- **Person surface:** the profile tab `/profile/settings/sms`
  (`profile_settings_tabs/0`, after "Notifications").
- **Public route:** `POST <prefix>/webhooks/sms/twilio/:integration_uuid`, the
  provider's status callback (`route_module/0`).

## What this module does NOT do

- **No inbound SMS.** STOP replies are not read. That a number opted out is
  learned from Twilio's 21610 on the next send, which switches that person's
  channel off.
- **No second real provider.** `PhoenixKitSms.Provider` is the behaviour and
  `Providers.LogOnly` is the test stand-in. A new provider is a module plus a
  `Providers` entry, never a branch inside the Twilio module.
- **No country rules.** Numbers are E.164 and nothing more; confirmation codes
  are not restricted by country.
- **No uninstall.** See "Database & migrations".

## Commands

```bash
mix deps.get
mix test.setup         # once: creates phoenix_kit_sms_test (mix test.reset drops and recreates it)
mix test               # aborts if the database is unreachable; PK_SMS_SKIP_DB=1 runs unit tests only
mix precommit          # format, compile --warnings-as-errors, gettext up to date, unused deps, hex.audit, credo --strict, dialyzer, docs --warnings-as-errors
```

`test.setup` and `test.reset` run in the test environment (`cli/0` in `mix.exs`):
the test repo they name is compiled only there.

Repo-local aliases:

- `mix quality`: `format` + `credo --strict` + `dialyzer` (applies formatting).
- `mix quality.ci`: the same with `format --check-formatted`. It checks the
  formatting and does not apply it, so run `mix format` first.

`test_helper.exs` builds the schema on every run: core's chain through
`PhoenixKit.Migration.ensure_current/2`, then this module's chain. Connection
settings come from `PGHOST`, `PGUSER`, `PGPASSWORD`, `PGDATABASE` and `PGPOOL`;
`MIX_TEST_PARTITION` is appended to the default database name.
To run many suites at once on a shared server, lower the pool and the case count
together: `PGPOOL=8 mix test --max-cases 6`.

`phoenix_kit` resolves from Hex. To run against a local checkout, export
`PHOENIX_KIT_PATH=../phoenix_kit`: `pk_dep/3` in `mix.exs` swaps in a `path:`
dep at resolve time. Never commit a hand-edited `path:` tuple.

`mix.lock` pins core at the **floor** (3.13.0), so the suite proves the code
against the oldest core it admits. A plain `mix deps.update --all` moves core
off it. Use `PHOENIX_KIT_FLOOR=1 mix deps.update --all` instead;
`core_pin_conformance_test.exs` fails on a lock that is off the floor.

## Conventions

- **Module key** `"sms"` is the same in `module_key/0`, the permission, both
  tabs' `:permission` and the settings prefix (`sms_*`).
- **The core floor is what the code may use.** Anything newer than core 3.13.0
  means raising the floor in the same change (`mix.exs`, the README, this file,
  the CHANGELOG and `core_pin_conformance_test.exs`, then
  `PHOENIX_KIT_FLOOR=1 mix deps.get`). Nothing in the code asks which core is
  running: a branch for a core below the floor is dead code, so raising the
  floor removes it.
- **The settings tab describes its page** for core's Settings overview and
  search: `metadata` of `settings_tabs/0` (`description`, `keywords`, `search`).
  Its labels are the page's own msgids, and `settings_live_test.exs` fails on
  one the page no longer shows. A new block or setting on the page goes there
  too.
- **Paths.** Every link and navigation goes through `PhoenixKitSms.Paths`. A
  test fails on a `Routes.path("…")` literal anywhere else.
- **LiveViews** `use Phoenix.LiveView` directly and import core components with
  `only:`, so core's auto-import block does not apply and no component name can
  collide with core's.
- **Permission on every event.** A LiveView keeps the scope it got at mount, so
  every event that writes, sends or pushes data re-checks through
  `PhoenixKitSms.Web.Access.allowed?/1`. That checks the current session too, so
  a revoked role or a logged-out session stops the page. Live updates check
  before they push.
- **Gettext.** The module's own backend is `PhoenixKitSms.Gettext`. The
  catalogue in `priv/gettext` holds `default.pot`, plus `en` (its `msgstr`
  repeats the msgid, the English text), `et`, `ru`, `uk`, `de` and `fr`.
  - After changing a string: `mix gettext.extract --merge`, fill `et`, `ru`,
    `uk`, `de` and `fr`, and clear every `#, fuzzy`. A new language is
    `mix gettext.merge priv/gettext --locale <code>`, then its code in
    `gettext_catalogue_test.exs`.
  - A text for a person (the confirmation code, the summary, a note) is read
    under the base language of their locale, `PhoenixKitSms.Locale.base/1`:
    Gettext does not reduce `uk-UA` to `uk` itself. Texts that go out as SMS
    keep to GSM-7 where the language allows (no `ʼ`, no non-breaking space),
    which is why `de` and `fr` stay GSM-7 while `uk` and `ru` are always UCS-2
    (and `et` whenever it needs `õ`).
  - `precommit` fails on an out-of-date `default.pot`. Moving code changes its
    `#:` references, so re-extract after any edit to a file with strings.
  - `gettext_catalogue_test.exs` fails on any msgid without a translation, an
    empty or fuzzy `msgstr`, an obsolete entry, a wrong `Plural-Forms`, or a
    `%{placeholder}` that differs from the English text.
- **daisyUI 5 only** (`fieldset`, `fieldset-legend`, `fieldset-label`, no
  `*-bordered`). Checkboxes use core's `<.checkbox>`.
- **Content-Security-Policy.** No inline `<script>` or `<style>`, no inline
  event handlers, no JavaScript shipped; `csp_inline_tags_test.exs` keeps it so.
  If a page ever needs one, take the nonce through a feature-detecting helper,
  as `phoenix_kit_hello_world`'s `Web.CSP` does.
- **`enabled?/0` never raises.** It rescues and catches `:exit`.
- **Settings** are read and written only through `PhoenixKitSms.Config`.
  `Config.readable?/0` tells "unreadable" apart from "off": a worker that cannot
  read the settings returns an error (Oban retries) instead of treating the
  module as off.

### Personal data

The phone number (`to`), the text (`body`) and the provider's error text are
personal data:

- `Message` derives `Inspect` without them, and they are `redact: true`, so a
  changeset does not print them either.
- Job args are uuids only.
- Logs carry exception **classes** and message uuids, never the message or the
  reason itself. A changeset prints values.
- Activity metadata and alert notifications carry kinds and codes, never a
  number or a text.
- The provider's free-text error is not stored; its code is.
- A confirmation code is stored only as an HMAC (keyed from `secret_key_base`,
  bound to user + number + code), and is masked in the log.
- Ecto logs bound parameters at `:debug`, and a number is one of them, so a
  production host must run above `:debug` (the README says so).

### Landmines

- **A message that may have left is never sent again.** The send step marks the
  row `sending` and commits **before** the HTTP call. Every re-entry stops on a
  row that is not `queued`: an Oban retry, a Lifeline rescue, a duplicate job,
  the sweeper.
  - Only an answer that proves Twilio did not take the message is `:transient`
    and may be retried: refused connection, unknown host, 429, and a 503 in
    Twilio's error shape.
  - Everything else is `:unknown_outcome`, left to the callback and the sweeper:
    a timeout, a dropped connection, a 500/504, a 2xx without a SID.
  - Req runs with `retry: false` and `redirect: false`. Do not turn either on.
- **Status moves only forward.** `Messages.transition/4` is a single
  conditional `UPDATE … WHERE status IN (sources)` by rank, so a late `sent`
  after `delivered` does nothing. Never write a status directly.
- **Lock order is row → number → site.** Caps take `pg_advisory_xact_lock`
  inside the send step's transaction, after the row's `FOR UPDATE`, and count
  again under the lock. Other keys: `pk_sms_verify` (code budgets),
  `pk_sms_held:<user>` (the 50-held cap), `pk_sms_test:<actor>` (admin test sends),
  `pk_sms_alert:<kind>` (once a day).
  Taking them in another order can deadlock.
- **The gate decides twice.** `Gate.decide/2` runs when the row is written and
  again in the send step (and in the sweeper and the release). A setting changed
  in between wins.
- **Held rows need a time to be released.** `ReleaseWorker.schedule/1` only
  sees held rows with a `hold_until`. A row held while the window could not be
  evaluated (`hold_until: nil`) is given "now" by the sweeper once the gate
  would let it go.
- **A notification row always has its person.** `Message.create_changeset/1`
  requires `user_uuid` for `source: "notification"`. The send step takes one
  without a person for one whose person was deleted mid-delivery: it is blocked
  and blanked, not sent.
- **Core runs `before_user_delete/1` outside its delete transaction**, once,
  whether the module is on or not. `UserDeletion` must never raise, and it logs
  (rather than skips silently) when it cannot check the tables.
- **The verification code is sent synchronously and never through a job**
  (`source: "verification"`, `verbatim: true`), so a Twilio trial account's
  template never replaces it.

## Architecture

```
lib/phoenix_kit_sms.ex            the PhoenixKit.Module callbacks, send/3
lib/phoenix_kit_sms/
  outbound.ex                     the body of send/3: input checks → Gate → Messages.create
  gate.ex                         the one decision: mode, allowlist, working window
  limits.ex                       per-number and site caps (rolling 24 h, under advisory locks)
  window.ex                       the working-hours window, DST-aware, in the site's IANA zone
  held.ex                         what the sweeper does with held rows that are due
  messages.ex                     the log: create (row + job in one transaction), transition, events, list, PubSub
  config.ex / health.ex           settings and their defaults / the settings page's banners
  account.ex / verification.ex    a person's channel state / number confirmation by code
  notification_channel.ex         PhoenixKit.Notifications.Channel implementation
  alerts.ex                       once-a-day "SMS stopped going out" to the watchers (sms_alerts)
  text.ex / phone.ex / summary.ex GSM-7/UCS-2 segments and fitting / E.164 / the summary text
  locale.ex                       the base language a person's locale is read under (uk-UA → uk)
  user_deletion.ex                the before_user_delete/1 erasure
  migrations.ex / expected_schema.ex   the chain / its generated manifest
  paths.ex                        every page path
  provider.ex, providers.ex, providers/   the behaviour, lookup, Twilio (+ validator), LogOnly
  schemas/                        Message, Event
  workers/                        Send, Release (per person), Sweep (*/10 cron), Cleanup (daily cron)
  web/                            LogLive, SettingsLive (+ SettingsForm), ProfileLive, Access, Components,
                                  WebhookController, Routes
```

- **Statuses:**
  - live: `queued` → `sending` → `sent` → `delivered`;
  - also `held`;
  - final: `delivered`, `undelivered`, `failed`, `merged`, `blocked`, `logged`.
- **Sources:** `api` (the host's own), `notification`, `verification`, `test`
  (the settings page).
- **Modes:** `log_only` (the default: nothing leaves), `allowlist`, `live`.
- **Queue:** `sms` (`oban_queues/0` → `sms: 5`).
  - Crons: `SweepWorker` `*/10 * * * *` and `CleanupWorker` `17 3 * * *`.
  - Without the queue ordinary messages wait. Synchronous verification still runs.
- **PubSub:** `{:sms_status, uuid, status}` on `"phoenix_kit_sms:status"` of
  core's own `PhoenixKit.PubSub.Manager` (not the host's PubSub). It is
  broadcast after commit. The log page reloads at most once per
  `:log_reload_after_ms` (1 s by default; 0 in tests).
- **Activity actions** (module `"sms"`):
  - from `Alerts`, once a day per kind: `sms.limit_reached`,
    `sms.no_connection`, `sms.account_failure`;
  - `sms.number_failure`, when a person's channel is switched off;
  - from the settings page: `sms.settings_changed`, `sms.mode_changed`,
    `sms.test_sent`.

### Data model

| Table | Holds | Keys and constraints |
|---|---|---|
| `phoenix_kit_sms_messages` | one row per message: `to`, `body`, `status`, `source`, `mode`, `provider`, `integration_uuid`, `provider_message_id`, `notification_uuid`, `type_key`, `tags`, `error_code`, `hold_until`, `summary_uuid`, `summary_count`, `dedup_key`, `attempts`, `price`, and a time per stage (`queued_at`, `sent_at`, `delivered_at`, `failed_at`) | `user_uuid` → `phoenix_kit_users`, `ON DELETE SET NULL`; a `CHECK` on `status`; unique `(provider, provider_message_id)` where the id is set; unique `dedup_key`; a GIN index on `tags` |
| `phoenix_kit_sms_events` | the provider's status reports for a message: `event_type`, `provider_status`, `error_code`, `payload`, `occurred_at` (no `updated_at`) | `message_uuid` → messages, `ON DELETE CASCADE` |

Both use UUIDv7 primary keys named `uuid` and `utc_datetime_usec` timestamps.
A person's channel state (the confirmed number, on or off) is not in these
tables: it is core's, in the user's `custom_fields["notification_channel:sms"]`.

### Settings keys

Module `"sms"`, read and written only through `PhoenixKitSms.Config`, whose
moduledoc has the defaults and bounds: `sms_enabled` (the module switch),
`sms_integration_uuid`, `sms_mode`, `sms_allowlist`, `sms_window_enabled`,
`sms_window_days`, `sms_window_from`, `sms_window_to`, `sms_timezone`,
`sms_limit_user_day`, `sms_limit_global_day`, `sms_retention_days`,
`sms_summary_threshold` and `sms_alert_watchers`. The Auth Token is in the
integration, never in a setting.

### Permissions

One key, `"sms"` (`permission_metadata/0`), with no sub-permissions: it opens
the log and the settings page, and `Web.Access.allowed?/1` checks it again on
every event. The profile tab needs no permission, only the signed-in person's
own session. The webhook is public and is authenticated by the provider's
signature.

Every rule in the code is referenced as `R1`–`R30` in moduledocs and comments.
They are the module's design rules from its original specification, which is
not in this repository; the moduledoc that cites one states the rule it
implements.

## Database & migrations

- Two tables, `phoenix_kit_sms_messages` and `phoenix_kit_sms_events`, are
  created by the module's **own** chain, `PhoenixKitSms.Migrations` (V1).
  - Core's chain does not create them; nothing about them is in core's
    `ExpectedSchema` or `ModuleOwnedTables`.
  - The FK to `phoenix_kit_users` means the chain runs after core's, which
    `mix phoenix_kit.update` does.
- **Version marker:** `COMMENT ON TABLE phoenix_kit_sms_messages IS
  'pk_sms_schema:<N>'`. `up/1` re-reads it before changing anything.
- **Prefix:** every statement is qualified with the validated prefix, and both
  schemas `use PhoenixKit.SchemaPrefix` (`schema_prefix_conformance_test.exs`).
- **Idempotent:** every statement guards itself (`IF [NOT] EXISTS`), and
  `test_helper.exs` replays the chain on each run.
- **`down/1` to 0 drops both tables with their data.** The host migration
  `mix phoenix_kit.update` writes calls it on `mix ecto.rollback`, as for the
  other modules that drop on down.
- **`expected_schema/0`** returns `PhoenixKitSms.ExpectedSchema`, generated
  from the chain for `mix phoenix_kit.doctor` / `repair`.
  - **Regenerate it after any change to the chain** (the command is in its
    header; run it from a core checkout against a scratch database:
    `createdb …`, then `PGDATABASE=… MIX_ENV=test mix run
    dev_docs/squash/generate_module_manifest.exs …`, then `dropdb …`).
  - `test/integration/expected_schema_test.exs` fails while it is stale.

### Adding a version

Add `V<N>` statements to `up_statements/2` / `down_statements/2` and bump
`current_version/0`. Keep every statement guarded, regenerate the manifest, and
extend `migrations_test.exs`. Hosts pick it up with `mix phoenix_kit.update`.

## Testing

- **HTTP never leaves.** Twilio goes through `Req.Test` stubs
  (`config :phoenix_kit_sms, :req_options, plug: {Req.Test, …}`), and the
  default provider in tests is `LogOnly`.
- **Support** (`test/support/`): `SmsCase` (fixtures, `live!/0`,
  `put_config!/2`, window helpers, Twilio stubs), `DataCase`, `LiveCase` (a test
  endpoint and router mounting the pages), and `Fixtures` (`user_with/2`,
  `session_token/1`).
- **Integration tests** are tagged `:integration` through `DataCase`. The run
  aborts when the database is unreachable instead of quietly skipping them.
- **Concurrency tests** (`concurrency_test.exs`) run outside the sandbox against
  real transactions and clean up after themselves. Keep them that way when
  touching the locks.
- **Known noise:** `[warning] [PhoenixKitSms] the outcome of message <uuid> is
  unknown; left to the callback` lines in a green run come from the tests that
  exercise unknown outcomes.
- **A fix comes with a test that fails without it.**
- **Guards:**
  - `core_pin_conformance_test.exs`: the pin, and the lock at the floor;
  - `schema_prefix_conformance_test.exs`;
  - `csp_inline_tags_test.exs`;
  - `gettext_catalogue_test.exs`;
  - `paths_test.exs`;
  - `integration/expected_schema_test.exs`.

## Feature notes

None. The module has no `dev_docs/guides/` yet: its rules are in Conventions and
in the moduledocs. A guide added there gets one line here that states the
constraint, then the link.

## Versioning & releases

SemVer. The version is single-sourced in `mix.exs` (`@version`); `version/0`
reads it at compile time and the behaviour test asserts against
`Mix.Project.config()[:version]`, so nothing else needs bumping.

Release procedure (the steps the maintainer runs):

1. Bump `@version` in `mix.exs`; add a `CHANGELOG.md` entry headed `## x.y.z - YYYY-MM-DD`.
2. `mix precommit` clean.
3. Commit (`"Bump version to x.y.z"`) and push; verify the push landed.
4. `mix hex.publish`.
5. Tag, matching the form of the newest existing tag (`git tag --sort=-creatordate | head -1` shows it), and push the tag.
6. GitHub release via `gh release create` if the repo does those (`gh release list` shows whether it does).

Tags are immutable pointers: never tag before the commit is pushed and the
publish has succeeded.

## Pull requests & commits

- Commit messages start with an action verb (`Add`, `Update`, `Fix`, `Remove`, `Merge`).
- Version bumps and CHANGELOG entries land with the release commit on upstream, not in feature PRs.
- Use `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM` or `NITPICK` for findings.

## Review files

Follow PhoenixKit core's layout. See [dev_docs/README.md](dev_docs/README.md)
for examples and [the PR guide](dev_docs/pull_requests/README.md) for the
required PR summary and optional follow-up.

| Scope | File |
|---|---|
| One numbered pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
| Everything since the last release | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
| Direct commits, a batch of merges, a topic or a period | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

- Only pull requests use a year directory. Use the target version for a release review.
- For several PRs, write a review per PR and put the combined summary in `dev_docs/reviews/`.
- Save each review in the repository. Reviewers share the folder and write
  separate files. Never edit another reviewer's file. For a repeat review,
  append a section to your own file or add `{AGENT}_REVIEW_{YYYY-MM-DD}.md`.
- Cite the commits that fixed findings once available. Use `git mv` to move
  tracked documents and update references to the old paths.

## TODOs

Open points from the review of PRs #1 and #2 (details and reasoning in their
`CLAUDE_REVIEW.md`):

- Rows are pinned to the connection current at creation; a deleted connection
  fails held rows.
- Callbacks are verified against a URL rebuilt at callback time; storing the
  signed URL would survive a `site_url` change.
- `Web.Access` reads a database error as "permission revoked".
- Settings `refresh/1` runs on both mount renders.
- Alert watchers are not re-checked for the permission when told.
- No inbound STOP handling.
