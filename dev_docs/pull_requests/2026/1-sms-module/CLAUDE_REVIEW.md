# Code Review: PR #1 — SMS module: sending through Twilio, message log, admin pages, notification channel

**Reviewed:** 2026-12-10
**Reviewer:** Claude (claude-opus-5-5)
**Author:** Tymofii Shapovalov (timujinne)
**Head SHA:** a02c4b9cc05e94eec049a185660197d59f6c705a
**Status:** Open (stacked under #2)

---

## Summary

The first import of the SMS module: about 8,600 lines under `lib/` and 36 test
files. It adds a send API with a log row per message, Oban workers, a gate
(mode, working window, daily caps under advisory locks), Twilio with
signature-checked callbacks, the admin log and settings pages, a notification
channel with phone confirmation, and its own migration chain.

The review read the whole of `lib/` in four slices: the send pipeline, the
workers/providers/webhook, verification/channel/data, and the web layer. It
traced each of the PR's claims end to end.

**Verdict: high quality, merge after the fixes below.** No critical bug was
found. The core guarantees hold:

- **No double send.** The row is marked `sending` under `FOR UPDATE` and
  committed before the request. Every re-entry stops on a non-`queued` row
  (retry, Lifeline, duplicate job, sweeper). Req runs with `retry: false` and
  `redirect: false`.
- **Caps are race-free.** Locks are `pg_advisory_xact_lock` inside the
  transaction, always taken in the order row → number → site. The count is
  re-read under the lock.
- **Callbacks are verified correctly.** The Twilio signature check matches
  Twilio's documented example, uses a constant-time compare, and rebuilds the
  URL from settings rather than from the request.
- **Confirmation codes are sound.** Codes come from `:crypto.strong_rand_bytes`,
  only an HMAC bound to user + number + code is stored, `secure_compare` is used,
  and attempts are counted under core's row lock.

The fixes below are edge cases. The two that matter most are a held row that
was stranded (#2) and a text sent to a user deleted mid-delivery (#3).

Gate before the fixes: 765 tests, 0 failures, but **`mix precommit` failed on
the PR's own head** (dialyzer, 7 errors — finding 7). After the fixes:
773 tests, 0 failures, `mix precommit` clean (format, compile
`--warnings-as-errors`, gettext up to date, unused deps, credo `--strict`,
dialyzer).

---

## Findings fixed in this review

### 1. [BUG - MEDIUM] A 500 or 504 from Twilio was sent again

**File:** `lib/phoenix_kit_sms/providers/twilio.ex` (`handle_send/1`)

Any 5xx in Twilio's error shape counted as `:transient`, so the worker retried
it. A 500 or a 504 can follow a message Twilio already created, so the retry
sends a second paid SMS. That breaks the module's own headline rule: a message
that may have left is never sent again.

**Fix:** only a 503 in Twilio's error shape is transient. Every other 5xx is
`:unknown_outcome`, left to the callback and the sweeper. The moduledoc is
updated. The test now covers 503 → transient and 500/504 → unknown. (The
previous test asserted the opposite on purpose; this is a judgment call that
favours "never twice" over "never lost".)

### 2. [BUG - MEDIUM] A person's held row without a release time was stranded

**File:** `lib/phoenix_kit_sms/held.ex` (`hand_to_release/2`)

A notification written while the window cannot be evaluated is `held` with
`hold_until: nil`. This is the default on a site whose `time_zone` is a legacy
offset. For a row with a user, the sweeper updated the row only on
`{:held, until}` and then called `after_hold/1`. But
`ReleaseWorker.schedule/1` → `earliest_hold/1` ignores rows without a time, so
no job was ever scheduled. Two ways this bit:

- The admin switched the window off. The gate then answered `:send` on every
  pass, and 24 h later the row was blocked as `no_timezone`.
- The admin set a zone while the window was open. The same thing happened.

**Fix:** when the gate answers anything but `{:held, _}` for a row without a
time, the sweeper sets the row's time to now, so the release job takes it and
decides again. Test: `sweep_worker_test.exs`, "a user's row held without a time
is handed to the release once the gate lets it go". It fails without the fix.

### 3. [BUG - MEDIUM] A notification could reach a user deleted while it was being delivered

**Files:** `lib/phoenix_kit_sms/workers/send_worker.ex`,
`lib/phoenix_kit_sms/schemas/message.ex`

Core runs `before_user_delete/1` before the DELETE and outside its transaction.
In the gap, a delivery job can still find the user and write a `held` or
`queued` row with the number and the text. The DELETE then sets `user_uuid` to
NULL (`ON DELETE SET NULL`). From there:

- the row is treated as a host's own message and sent to someone who is gone;
- its number and text stay in the log, out of reach of any erasure by user.

The window is milliseconds to seconds, so this is rare, but it is a
right-to-erasure leak.

**Fix:**

- The send step now blocks a `source: "notification"` row with no user as
  `erased`, and blanks `to`, `body`, `error_message`, `tags` and `dedup_key`.
  Held rows reach it through the sweeper's release.
- `Message.create_changeset/1` now requires `user_uuid` for
  `source: "notification"`, so a host cannot create the ambiguous case on
  purpose. `send/3` documents this.
- Two tests that inserted user-less notification rows to mean "no person" now
  use `source: "api"`.
- New tests are in `send_worker_test.exs` and `send_test.exs`.

### 4. [BUG - MEDIUM] The number and text printed when a changeset was inspected

**File:** `lib/phoenix_kit_sms/schemas/message.ex`

`@derive {Inspect, except: [...]}` covers only the struct.
`Inspect.Ecto.Changeset` prints `changes` in full, so a host that logs
`{:error, changeset}` from `send/3` leaked both. That happens, for example, on
an FK violation when the user is deleted mid-call.

**Fix:** `to`, `body` and `error_message` are now `redact: true`. The test
covers a changeset; it fails without the fix.

### 5. [IMPROVEMENT - MEDIUM] `Text.fit/2` was quadratic on a long text after the link

**File:** `lib/phoenix_kit_sms/text.ex` (`cut_before/2`)

The first attempt tried every length of the text before the link, up to 480,
against the link plus the whole, unbounded text after it. Each try was a full
NFC/length/encoding pass. The cost:

- 120 words before the link and 120k characters after it took about 15 s.
- 10k characters after it took 0.4–1.2 s.

`NotificationChannel.deliver/2` calls this, and so does core's message preview,
on every keystroke.

**Fix:** a tail that is over the limit on its own is answered at once. The
result is the same, because no candidate can be shorter than the tail. The test
asserts under 1.5 s; it took 14.8 s without the fix.

### 6. [IMPROVEMENT - MEDIUM] The SMS log page reloaded once per status change

**File:** `lib/phoenix_kit_sms/web/log_live.ex` (`schedule_reload/1`)

Every status change of a row not on screen reloaded each open log page at once.
A reload is a permission check against the database (session, user, roles),
`count(*)` and a page query. `reload_pending?` merged only changes already in
the mailbox. A notification to 1,000 people (3–4 moves per row) therefore cost
every admin with `/admin/sms` open thousands of query sets.

**Fix:** the reload waits `:log_reload_after_ms` (1 s by default; 0 in tests,
which keeps the existing tests deterministic). One reload takes in everything
that arrived meanwhile. The new test checks that a burst of five changes is one
delayed reload.

### 7. [IMPROVEMENT] `mix precommit` failed on the PR's head (dialyzer)

The PR lists format, `credo --strict` and the gettext check as clean, but
`precommit` ends in `quality.ci`, which runs dialyzer: 7 errors.

- Two are real dead code: `send_worker.ex` matched an `other` from `finish/3`,
  which always answers `{:done, _}`, and `validator.ex` had a non-binary
  `base_locale/1` clause for a value `Gettext.get_locale/1` never returns. Both
  were removed.
- The rest are known opaque-type false positives: the Gettext backend
  (`Expo.PluralForms`) and two `Multi.new() |> Multi.run(...)` pipelines. They
  go in a new `.dialyzer_ignore.exs`, scoped per file and warning type, with
  the same entries as the sibling packages.

The `Inspect protocol has already been consolidated` warnings printed during
`gettext.extract`'s recompile are pre-existing and harmless.

### 8. [NITPICK] No core-pin conformance test

AGENTS.md asks every new module to copy one. Added
`test/phoenix_kit_sms/core_pin_conformance_test.exs`: floor 3.10.0, ceiling
< 4.0.0. It passes trivially while `PHOENIX_KIT_PATH` points the dependency at
a checkout.

---

## Findings not fixed (on record)

### 9. [IMPROVEMENT - MEDIUM] Rows are pinned to the connection current when they were created

`outbound.ex` stores `Config.integration_uuid()` on every row, and
`send_worker.ex` prefers `row.integration_uuid`. Rows held over a weekend while
the operator replaces and deletes the old Twilio connection retry for an hour,
then end `failed/no_connection`.

Not fixed: whether a message should follow a connection change is a product
decision. Pinning is right for an explicit `:integration_uuid`. Suggested
change: store the uuid only when the caller passed one, or fall back to the
current setting when the pinned one is gone.

### 10. [IMPROVEMENT] Callbacks are verified against an address rebuilt at callback time

`webhook_controller.ex` with `callback_url.ex`. If `site_url` changes, or the
settings read fails and falls back to the endpoint URL, the rebuilt URL differs
from the one Twilio signed. The callback gets a 403, Twilio does not redeliver,
and the row stays `sent`. Storing the signed URL on the row would close this.
Not fixed: rare, and it needs a column.

### 11. [IMPROVEMENT] A brief database error reads as "permission revoked"

`web/access.ex` rescues every error to `nil`. One pool timeout therefore sends
every open log page to `/admin` with "You do not have access to the SMS log."
That is fail-closed, so it is safe, but the message is misleading. With
finding 6 fixed, the trigger is far rarer. Not fixed.

### 12. [IMPROVEMENT] Heavy reads run on both the static and the connected mount

- `settings_live.ex` `refresh/1` (connections, four Health probes, config
  snapshots) runs on both renders.
- `profile_live.ex` calls `Account.load` twice per mount.

Not fixed: these are admin and profile pages with low traffic, and gating them
on `connected?/1` changes what the static render shows (the tests assert on it).
Worth doing when the pages are next touched.

### 13. [IMPROVEMENT] Two code requests at once can store the code that was not sent last

`verification.ex`: the SMS goes out first and the hash is written afterwards,
outside the budget lock. On a double click, the code the person received last
can be answered `:wrong`. This is a usability issue, not a security one: the
hash is bound to user and number. Not fixed.

### 14. [IMPROVEMENT] Site-wide confirmation budget (50 a day)

Five accounts each asking for 10 codes block confirmations for everyone for a
rolling 24 h. This is a deliberate guard against SMS pumping and the PR
documents it; noting it for sites with open sign-up.

### 15. [IMPROVEMENT] `Config.readable?/0` covers three keys

The final decisions also read the cap and window settings through getters that
fall back to the default. Inside the SendWorker transaction a DB failure aborts
it, so the row rolls back and retries; this is safe today, but by structure
rather than by intent. A non-DB failure, such as a cache exit, could end a row
`blocked` on a default cap.

### 16. [NITPICK] Smaller points

- `phone.ex`: `"+372 ( 0 ) 5555 1234"` slips past the `(0)` trunk guard. The
  8-digit minimum rejects real 7-digit numbers in Niue and Tokelau.
- Callback-only Twilio codes 30003/30008 are labelled `:retry`, but nothing
  retries after a callback. 30002 (account suspended) arriving by callback
  raises no `account_failure` alert.
- A pool-checkout timeout or a `:closed` pooled connection counts as unknown
  outcome even though the request most likely never left. That is safe, but
  the message is lost when there is no public callback address.
- `cleanup_worker.ex`: at most 50k rows a day, so a site sending more than that
  builds a backlog.
- `callback_url.ex` `public?/1` does not exclude 100.64.0.0/10 or 2001:db8::/32.
- The log's date filter uses UTC day boundaries; `components.ex` and
  `profile_live.ex` use fixed `%d.%m.%Y` date formats.
- There is no `Paths` module; about 15 `Routes.path("/admin/…")` literals
  (AGENTS.md convention).
- The log filter bar hand-rolls `<select>` and `<input>` where core's
  components would do. This is an adoption gap, not broken markup.

---

## Checked and correct

- **`PhoenixKit.Module` callbacks.** Names and arities match core 3.10.
- **Notification channel contract.** Every callback matches
  `PhoenixKit.Notifications.Channel`.
- **Migration.**
  - Core's chain does not create or claim either table: nothing in
    `ExpectedSchema` or `ModuleOwnedTables`.
  - The prefix is validated, and every statement uses `IF [NOT] EXISTS`.
  - Both schemas `use PhoenixKit.SchemaPrefix`.
- **Authorization.**
  - The log page checks the permission on mount, on every event and before
    every push.
  - The settings page checks on every event that writes or sends.
  - The profile page acts only on the user's own uuid and refuses an
    impersonated session.
- **Crafted input.** No `String.to_atom`, no `raw/1`, and integer parsing is
  bounded.
- **daisyUI 5.** No dead classes; checkboxes use core's `<.checkbox>`.
- **Component names.** None collides with core's (the LiveViews import core
  components explicitly with `only:`).
- **PII.**
  - Job args are uuids only.
  - Logs carry exception classes and message uuids.
  - The provider's free-text error is not stored.
  - Callback payloads are whitelisted.
- **GSM-7 and UCS-2 segment counting.** 160/153 and 70/67 are correct,
  including characters above U+FFFF.
