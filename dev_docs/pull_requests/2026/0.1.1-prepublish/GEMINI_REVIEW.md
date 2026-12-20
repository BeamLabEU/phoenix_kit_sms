# PhoenixKitSms 0.1.1 prepublication & PR #3 review

**Reviewed:** 2026-12-20
**Reviewer:** Gemini
**Base commit:** `d17107808f93554f7e8ba4375852059618e50bd0` (Merge PR #3 — Add Ukrainian, German and French translations, by Tymofii Shapovalov / Dmitri Don), plus the local `0.1.1-prepublish` candidate edits by Codex
**Status:** Ready for commit and release (uncommitted local candidate; publication and tagging remain pending)

---

## Summary and verdict

Reviewed PR #3 (`3-uk-de-fr-translations`, the only PR merged since `0.1.0`) together with Codex's uncommitted `0.1.1-prepublish` fixes against locked `phoenix_kit` `3.12.0`:

- Confirmed PR #3's `uk`, `de`, and `fr` catalogues (now 237 entries across all six locales), GSM-7 guards, plural forms, and `Locale.base/1` usage across confirmation codes, summaries, editor notes, alerts, and the Twilio connection check.
- Confirmed Codex's four `0.1.1` fixes (`Locale.for_url/1`, `ReleaseWorker` summary URL fitting and regional routing, `Alerts` regional link and `Locale.base/1` consolidation, `Text.note/1` base-language lookup with dialect restoration, and `Twilio.Validator` rejecting statusless HTTP 200 responses).
- Found and fixed three concrete defects (a `nil`/non-binary crash in `Locale.for_url/1`, a whitespace-only status misclassification in `Providers.Twilio.Validator`, and a flaky `Oban.Registry` teardown race reproduced on the first full suite run) plus one typespec tightening in `Text.note/2`.

**Verdict: good.** All checks pass with zero warnings and zero failures; the V1 schema and dependency requirements are unchanged from `0.1.0`.

---

## Findings

### 1. [BUG - MEDIUM] `Locale.for_url/1` raised `FunctionClauseError` on `nil` or non-binary input — fixed

`lib/phoenix_kit_sms/locale.ex`, `for_url/1`.

`Locale.base/1` accepts `String.t() | nil` (and any non-binary) and falls back to `"en"`, matching `Summary.text/3` and the rest of the module's locale helpers. The newly added `Locale.for_url/1` had no `when is_binary(locale)` guard and no fallback clause, passing `nil` straight to `Regex.match?/2` and raising `FunctionClauseError`.

- **Failure scenario:** Any caller forwarding a missing/untyped locale (`Locale.for_url(nil)`) crashes instead of defaulting to `"en"`.
- **Fix:** Guarded `for_url(locale) when is_binary(locale)`, added `def for_url(_locale), do: "en"`, and widened `@spec for_url(String.t() | nil) :: String.t()`.
- **Regression test:** Extended `test/phoenix_kit_sms/locale_test.exs` with `nil` and `:uk` (fails with `FunctionClauseError` without the fix).

### 2. [BUG - MEDIUM (TEST SUITE)] `stop_supervised!(Oban)` raced `Oban.Registry` cleanup — fixed

`test/phoenix_kit_sms/messages_test.exs:70`, `test/phoenix_kit_sms/web/settings_live_test.exs:486`, `test/support/sms_case.ex`.

Reproduced on the baseline `mix test` run (`--seed 232872`):

```text
1) test create/1 a job that cannot be inserted rolls the row back (one Multi) (PhoenixKitSms.MessagesTest)
   test/phoenix_kit_sms/messages_test.exs:68
   Expected exception RuntimeError but nothing was raised
```

- **Failure scenario:** `stop_supervised!(Oban)` stops the `Oban` supervisor, but `Oban.Registry` removes the ETS entry asynchronously on `:DOWN`. Immediately calling `Messages.create/1` (`Oban.insert/1` in `:manual` mode) reads the stale `{dead_pid, config}` entry from `Oban.Registry.config(Oban)` and writes the job directly to PostgreSQL without messaging `dead_pid`, so `Messages.create/1` succeeds instead of raising. In `settings_live_test.exs`, restarting `Oban` immediately after `stop_supervised!(Oban)` can similarly race `{:already_registered, old_pid}`.
- **Fix:** Added `SmsCase.stop_oban!/0` to stop `Oban` and wait until `Oban.Registry.lookup(Oban)` is `nil`, and updated both tests to call it.
- **Verification:** Re-ran `mix test --seed 232872` (passed cleanly) and repeated `messages_test.exs` across runs.

### 3. [BUG - LOW] `Providers.Twilio.Validator` treated a whitespace-only status as inactive instead of missing — fixed

`lib/phoenix_kit_sms/providers/twilio/validator.ex`, `account_status/1`.

`account_status/1` checked `is_binary(status) and status != ""`, so `%{"status" => "   "}` returned `{:error, "The Twilio account is not active"}` instead of `{:inconclusive, "Twilio did not return an account status"}`.

- **Fix:** Trimmed `status` before checking emptiness so blank/whitespace-only status values return `{:inconclusive, ...}` through `missing_status/0`. Re-extracted Gettext catalogues (`mix gettext.extract --merge`) to keep `#:` references current.
- **Regression test:** Added `%{"status" => "   "}` to `test/phoenix_kit_sms/providers/twilio/validator_test.exs`, and expanded the validator locale test to cover all six shipped locales (`en`, `et`, `ru`, `uk`, `de`, `fr`) plus regional dialect reduction (`uk-UA`, `de_AT`, `fr-CA`).

### 4. [NITPICK] `Text.note/2` typespec omitted `nil` — fixed

`lib/phoenix_kit_sms/text.ex`, `note/2`.

`Text.note/2` delegates to `Locale.base/1` (which handles `nil` as `"en"`), so its spec was widened from `@spec note(String.t(), String.t()) :: String.t()` to `@spec note(String.t(), String.t() | nil) :: String.t()`, matching `Summary.text/3`.

---

## Checked and correct

- **Core 3.12.0 compatibility:** Verified `RecipientLocale.global_locale/1`, `Routes.path/2`, `Routes.url/2`, and `Languages.url_locale_segment/1` in `deps/phoenix_kit`. Passing hyphenated lowercase dialects from `Locale.for_url/1` resolves sibling dialects (`/fr-ca/...`) when enabled and collapses non-enabled or base-owning dialects to their base segment (`/de/...`, or prefixless when primary).
- **Summary fitting (`ReleaseWorker` + `Text.fit/2`):** Probed across `en`, `uk-UA`, and `fr-CA` for URLs from 230 to 500 characters; output always stays within `<= 4` parts and `<= 480` characters, keeps the link intact whenever the link itself fits, and drops the link completely rather than truncating it when it does not.
- **Gettext catalogues:** Verified all six `.po` files (`en`, `et`, `ru`, `uk`, `de`, `fr`) have 237 entries each, zero fuzzy/obsolete/empty entries, zero leading/trailing/double/non-breaking/zero-width whitespace issues, consistent account/status terminology for the new `"Twilio did not return an account status"` entry, and GSM-7 safety for all SMS bodies in `en`, `de`, `fr` (and non-alert bodies in `et`).
- **Open items from PRs #1 and #2:** The documented TODOs in `AGENTS.md` (pinned connections on held rows, rebuilt callback URL on `site_url` change, fail-closed `Web.Access` on DB error, `SettingsLive` mount renders, watcher permission re-check, inbound STOP) remain intentionally unchanged for `0.1.1`.

---

## Verification

| Check | Result |
| --- | --- |
| `mix test --seed 232872` (PostgreSQL) | 907 passed, 0 failures |
| `PK_SMS_SKIP_DB=1 mix test` | 198 passed, 0 failures (709 excluded) |
| `mix precommit` | Passed (format, compile `--warnings-as-errors`, gettext up to date, unused deps, `hex.audit`, credo `--strict`, dialyzer) |
| `mix docs --warnings-as-errors` | Passed |

Ran with Elixir 1.19.6, OTP 28, and locked `phoenix_kit` 3.12.0. Twilio HTTP calls were stubbed via `Req.Test`; no live SMS were sent.
