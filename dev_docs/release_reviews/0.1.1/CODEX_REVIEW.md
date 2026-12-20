# PhoenixKitSms 0.1.1 prepublication review

Codex (GPT-6) reviewed the changes since 0.1.0 on 2026-12-20, starting from
Dmitri Don's merge of PR #3 on `main` at
`d17107808f93554f7e8ba4375852059618e50bd0`. The review covered the new
Ukrainian, German and French catalogues, regional language handling, the
dependency refresh and local release checks.

## Verdict

The corrected candidate passed the local release checks on PhoenixKit 3.12.0.
The dependency requirements and V1 schema remain unchanged. An upgrade from
0.1.0 needs no new SMS migration.

## Findings and fixes

Five tests failed against the original checkout and passed after the fixes.

| Priority | Observed behavior | Correction and regression coverage |
| --- | --- | --- |
| Medium | Test Connection accepted an HTTP 200 response with no account status, even an empty object. | `Providers.Twilio.Validator` requires an active status for success. Missing or empty status gives a translated inconclusive result. See `validator_test.exs`. |
| Medium | A Ukrainian summary on a long domain ended in `/admin/notifi…`. | `ReleaseWorker` passes the inbox URL to `Text.fit/2` before sending. The four-part limit still applies. See `release_worker_test.exs`. |
| Medium | A site serving French and Canadian French sent the Canadian recipient to `/fr/`. An alert link used a literal `/DE_at/` segment. | `Locale.for_url/1` normalizes the recipient's preference and lets core select the route. See `release_worker_test.exs` and `alerts_test.exs`. |
| Low | The notification editor showed the character count in English when its process locale was `fr-CA`. | `Text.note/1` now uses the same base-language lookup as `note/2` and restores the operator's locale. See `notification_channel_test.exs`. |

## Verification

- The original PostgreSQL suite passed 901 tests. The corrected suite passed
  907, including six new tests. The database-free run passed 198 tests and
  excluded 709 integration tests.
- `mix precommit` passed, including strict Credo, Gettext extraction, Hex
  audit and Dialyzer with its existing exclusions. All six catalogues
  contain 237 entries.
- `mix docs --warnings-as-errors` passed. The runtime version and generated
  source links both use the bare version `0.1.1`.

The tests used Elixir 1.19.6, OTP 28 and Req.Test stubs. Live Twilio delivery
and carrier behavior remain unverified. Publication and tagging are pending.
