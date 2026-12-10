# Code Review: PR #2 — Tell watchers when the site's SMS stop going out

**Reviewed:** 2026-12-10
**Reviewer:** Claude (claude-opus-5-5)
**Author:** Tymofii Shapovalov (timujinne)
**Head SHA:** e69ef052d36798a0dfab6f6cc9b9582edcec5496
**Status:** Open, stacked on #1 (only `5d0dbeb` and `e69ef05` are new)

---

## Summary

The module's daily alert entries were written only to the activity log:

- `limit_user` / `limit_global`
- `no_connection`
- `account_failure`

This PR also sends an in-app notification of a new type, `sms_alerts`, to the
module's watchers. Watchers come from the new `sms_alert_watchers` setting,
picked on the SMS settings page; with none, every active Owner is told. The
diff is +1,692/−157 over 15 files, and the new `alerts_test.exs` is 540 lines.

**Verdict: good, merge after #1.** No bug was found.

- **Once-per-day check.** It is double-checked correctly: an unlocked look,
  then `pg_advisory_xact_lock(hashtext("pk_sms_alert:" <> kind))` inside the
  transaction, a second look under READ COMMITTED, then the write. Watchers are
  told only after the commit, and every `notice/1` caller in `SendWorker` runs
  after its own commit.
- **Lock order.** Against `pk_sms_verify` and the cap locks the order never
  inverts, so there is no deadlock.
- **Picker.** Values not offered are refused, a stale save is refused before
  the write, and deleted users are filtered out.
- **User deletion.** The watcher removal is guarded separately from the message
  erasure, so neither stops the other.
- **Core APIs.** All of them exist with those signatures in core 3.10:
  `Roles.users_with_role`, `Permissions.users_with_permission`,
  `RecipientLocale.*`, `Routes.path/2` with `locale:`, and `Notifications.create`.

No code changes were made for this PR. The #1 fixes are merged into this
branch (`Merge the review fixes of PR #1 …`); the only conflict was the gettext
template's line references, which were regenerated. With them in, `mix
precommit` and the suite (822 tests, 0 failures) pass here. See
`../1-sms-module/CLAUDE_REVIEW.md`.

---

## Findings (none fixed — on record)

### 1. [IMPROVEMENT] Watchers are not re-checked for the permission when told

`lib/phoenix_kit_sms/alerts.ex` `watchers/0` filters only on `is_active`. The
`sms` permission (or Owner) is checked only when a watcher is chosen
(`watcher_candidates/0`), so an admin who is later demoted keeps receiving
alerts that link to `/admin/settings/sms`, a page they can no longer open.

Not fixed. The alerts carry only the kind (no number, text or provider message),
so nothing leaks. The fix would intersect the chosen list with the current
holders and fall back to the Owners when that leaves nobody. It would also mean
reworking `concurrency_test.exs`, which inserts raw role-less users outside the
sandbox. Worth doing when the alerts are next touched.

### 2. [IMPROVEMENT] `sms_alerts` can be routed to the SMS channel, where it cannot arrive

`Notifications.create` with `type:` fans out to every external channel the
watcher ticked. A watcher who ticks SMS for "SMS sending problems" gets an
alert SMS that is itself blocked (`limit_global`), failed (`no_connection`) or
refused again (`account_failure`). That is one wasted row or provider call per
watcher per day. There is no loop: the repeat `notice/1` finds today's entry
and stops.

The README already advises routing this type in-app, by e-mail or by Telegram.
Not fixed: silently skipping a channel the person ticked would be more
confusing than one useless row a day. A real fix is a per-type channel
restriction in core.

### 3. [IMPROVEMENT] The watcher lookups run on both mount renders

`settings_live.ex` `refresh/1` now also calls `assign_watchers/1`, which makes
three queries (the Owner role, users with the permission, a users query). It
runs on the static and on the connected render, like the rest of `refresh/1`
(#1 review, finding 12). Low traffic, so not fixed.

### 4. [NITPICK] An unrelated save resets unsaved watcher ticks

Saving the main settings form re-runs `refresh/1` → `assign_watchers/1`. Ticks
the operator had not yet saved in the separate watcher form are re-rendered
from the stored list and disappear without a message. Nothing stored is
overwritten: the stale check in `save_watchers` is correct.

### 5. [NITPICK] `tell/2`'s rescue almost never fires

`Notifications.create/1` rescues everything itself and answers
`{:ok, :skipped}`. An `{:error, changeset}` result is not logged by the module,
so a failed alert shows only in core's warning line. The "one watcher's failure
does not stop the rest" guarantee holds either way.

---

## Known edges named by the PR (agreed)

- Telling is at most once per kind per UTC day. If it fails after the day's
  entry is written, that kind stays silent until the next day.
- With no connection chosen, nothing is logged and so nothing is told.
- Watchers who switched the type off do not fall back to the Owners.
