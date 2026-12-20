# PhoenixKitSms 0.1.0 prepublication review

Reviewed on 2026-12-12 by Codex (GPT-6). This review covers the release candidate on `main` after PRs #1 and #2. The starting commit was Dmitri Don's `7cb598f0dba2c759306c1b7e10c4ab79107fa19c`. The fixes are in [5d260e9](https://github.com/BeamLabEU/phoenix_kit_sms/commit/5d260e94085ef5749b93d0d899d181493e28b497).

## Verdict

The revised candidate passed the local release checks against PhoenixKit 3.12.0. I found no remaining blocker in the paths exercised. The version, dependency lock, database schema and migration chain are unchanged. The package was built locally. Publication, tagging and a GitHub release remain with the maintainer.

**Host compatibility** — Run synchronous verification outside an Ecto transaction. A direct `PhoenixKitSms.send/3` with `source: "verification"` now returns `{:error, :in_transaction}` inside a transaction, before writing or contacting Twilio. Ordinary queued sends still support caller transactions. The README installation example tracks the 0.1.x series.

## Findings and fixes

### High priority

| Failure scenario | Fix and regression coverage |
| --- | --- |
| An outer transaction could roll back the send marker after HTTP, leaving a queued message eligible for a second paid send. Host Req options could also replay a request. | `Outbound` and `SendWorker` require an independent commit for delivery. `Providers.Twilio` forces retries and redirects off after merging options. Only HTTP 429 and a provider-shaped 503 allow an HTTP retry. `send_test`, `send_worker_test` and `twilio_test` exercise rollback, host overrides and non-429 client errors. |
| A profile event could arrive between session revocation and socket disconnect. The account itself could still be active. | `ProfileLive` uses `Web.Access` to recheck the session for code requests, confirmation and removal. `profile_live_test` revokes the token while keeping the page connected and verifies that all three operations stop. |
| A direct `Config.put(:allowlist, ...)` copied phone numbers into settings history. Host tags and deduplication keys could expose the same data in inspected rows and changesets. | `Config` suppresses value history for all allowlist writes. The settings page still audits changed keys. `Schemas.Message` redacts host metadata. See `config_test` and `message_inspect_test`. Hosts that used the direct API before this change should check historical activity records. The fix leaves existing history intact. |
| A late release could send or summarize expired notifications, or postpone them again before the sweeper ran. Queued rows entering a closed window could exceed the 50-row cap. | `ReleaseWorker` applies `Held` expiry rules under row locks before release or postponement. `SendWorker` uses the same per-user lock and cap as creation. See `release_worker_test` and `send_worker_test`. |
| A delayed attempt could stop counting a day after queueing. Cleanup could delete a message just sent after a long hold. Concurrent administrator tests could exceed the minute budget. | `Messages` accounts for recent attempts and unknown outcomes and preserves the first send timestamp. `CleanupWorker` protects recent sends. `Limits` serializes test-send checks and inserts per actor. `limits_test`, `cleanup_worker_test` and `concurrency_test` cover these paths, including ten simultaneous attempts with five admitted. |
| A partial settings save could enable paid delivery before a later write failed. Concurrent edits to opposite ends of the window could leave it inverted. | `SettingsForm` validates the merged window, writes log-only mode first and enables paid modes last. The displayed values and conflict check use the same snapshot. See `settings_form_test`. Saves still report partial writes if a database operation fails. |

### Other corrections

- A create response carrying a SID and a final delivery failure now records the code and runs the same number or account hook as a callback. Only a status change triggers it. Covered by `send_worker_test` and the signed webhook suite.
- Sweep and cleanup jobs return errors for unreadable settings. Cleanup checks the retention read itself. The sweeper fails abandoned masked verification rows without creating send jobs. Covered by `sweep_worker_test` and `cleanup_worker_test`.
- `Text.segments/1` conservatively keeps GSM extension pairs and UTF-16 surrogate pairs together. `text_test` covers the two- and four-part boundaries. The provider can still report a different segment count.
- Invalid UTF-8 and NUL in text metadata, and nested NUL in JSON tags, are rejected before PostgreSQL sees them. A filtered live log reloads when a shown message may leave the result set. Covered by `send_test` and `log_live_test`.
- Six real-transaction tests were missing the integration tag, breaking the documented database-free command. Gettext extraction now runs in a fresh VM during precommit to avoid recompiling redacted structs after protocol consolidation.

## Verification

| Check | Result |
| --- | --- |
| Original suite | 846 passed. The original database-free run had six failures. |
| Revised PostgreSQL suite | 871 passed, zero failures, including 25 new tests. Repeated with seeds 162322 and 484836 on a scratch database. |
| `PK_SMS_SKIP_DB=1 mix test` | 170 passed, 701 excluded |
| `mix precommit` | Passed compilation, formatting, Gettext, unused dependencies, Hex audit, strict Credo and Dialyzer with the existing exclusions |
| `mix docs --warnings-as-errors` | Passed |
| `mix hex.build` | Verified all 52 files byte-for-byte, the four dependency requirements and version 0.1.0. The archive excludes tests, development notes and build output. |

The tests ran with Elixir 1.19.6, OTP 28 and the locked Hex dependency on PhoenixKit 3.12.0. The suite exercised migrations, schema comparison, real transaction races, signed callbacks, LiveViews, deletion and translations. Twilio HTTP used Req.Test throughout. No live SMS, carrier billing or external callback routing was tested.

## Follow-up for Claude

- The callback verifier rebuilds the public URL. A site URL change can invalidate pending callbacks. A deleted integration can also strand messages pinned to it.
- Active, previously selected watchers still receive alerts after losing the SMS permission. This matches the documented policy. Changing that policy would also require reviewing Owner fallback and watcher selection.
- The module still learns about STOP through the provider's next refusal. It has no inbound reply endpoint.
- For a live rollout, verify the host's default Oban instance and repo, public HTTPS callback URL and production logging level. Start in log-only mode and use an authorized allowlisted number for a real delivery check.
