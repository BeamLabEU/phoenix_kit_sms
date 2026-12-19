# Code Review: PR #3 — Add Ukrainian, German and French translations

**Reviewed:** 2026-12-19
**Reviewer:** Claude (claude-fable-5-2)
**Author:** Tymofii Shapovalov (timujinne)
**Head SHA:** b9fb7913093c5bbed86d51a78de95c4f7ee5520e
**Status:** Open, mergeable (its base is one commit behind `main`: `599c504`,
`mix.lock` only, no conflict)

---

## Summary

The PR adds three catalogues, `uk`, `de` and `fr`, next to `en`, `et` and `ru`:
236 messages each, +4,235/−125 over 20 files, of which about 3,800 lines are
the three new `.po` files. Around them:

- `PhoenixKitSms.Locale.base/1`, one function that reduces a locale to its
  base language (`uk-UA` → `uk`). It replaces three private copies (`Summary`,
  `Text`, the Twilio validator) and is now also applied to the confirmation
  code, whose text used the process locale as it was.
- Wording fixes in the existing `et` and `ru` catalogues, and two near-identical
  "+372 5555 1234" msgids merged into one.
- A much wider `gettext_catalogue_test.exs`: per language, the same msgids as
  the template, no empty, fuzzy or obsolete entry, the `Plural-Forms` header
  against the entries, placeholders and markdown tokens against the English
  text, `en` equal to its msgid, and a GSM-7 guard on every text the module
  itself sends as an SMS.

**Verdict: good, merge.** No bug was found. One weakness in the new GSM-7
guard is fixed on the branch (finding 1); the rest are nitpicks.

What was checked end to end:

- **All 236 entries of `uk`, `de` and `fr` were read** against the English
  text, and every changed `et` and `ru` line. No error of meaning, no mixed-up
  language, no leftover English. Shared terms match core's own catalogues for
  the same languages (Integrations, Owner, Test Connection, Any status, the
  progress labels, Profile Settings).
- **The suite and the gate, on the PR merged with `main`:** `mix test` 901
  tests, 0 failures; `mix precommit` passes whole (format, compile
  `--warnings-as-errors`, gettext up to date, unused deps, `hex.audit`, credo
  `--strict`, dialyzer). The PR's note that precommit stops at `hex.audit` was
  true of its base and no longer holds after `599c504` (Lib upgrades).
- **The locale paths**, each traced to the code that sets the locale (see
  "Checked and correct").

Not checked: a live render in a browser (column widths, line breaks), and no
native speaker has proof-read the texts.

---

## Findings

### 1. [IMPROVEMENT] The GSM-7 guard passed on a msgid the catalogue does not have — fixed

`test/phoenix_kit_sms/gettext_catalogue_test.exs`, `lookup/3` and
`lookup_plural/5`.

The guard looks up seven msgids that are copies of strings in the code (the
confirmation code, the summary, the test body, four alert texts) and asserts
the result is GSM-7. The helpers took `elem(1)` of the backend's answer. For a
msgid the catalogue does not have, Gettext answers `{:default, msgid}`, which
is the English text, which is GSM-7. So the day one of those strings is
reworded in `alerts.ex` or `verification.ex` and the copy in the test is not,
the guard keeps passing for every language while checking nothing: a `ç` or a
`«` in the new French text would go out as UCS-2 at 70 characters a part
instead of 160.

**Fix:** both helpers match `{:ok, text}`. A stale msgid now fails with a
`MatchError` that names the answer.

**Fails without it:** with `"…there is no working SMS connection"` changed to
`"…SMS link"` in the test's list, the PR's helpers give 20 tests, 0 failures;
the fixed ones give 1 failure in "en, de and fr: the code, the summary, the
test body and the four alerts".

### 2. [NITPICK] `tokens/1` says "in order" and sorts — comment fixed

Same file. The comment on `tokens/1` said the tokens are compared in order;
the function sorts them, rightly, since a translation may move a placeholder.
The comment now says so. No behaviour change.

### 3. [NITPICK] Two spellings of one rule: `Locale.base/1` and core's `global_locale/1`

`lib/phoenix_kit_sms/locale.ex`; `lib/phoenix_kit_sms/alerts.ex:167`.

`Locale.base/1` is core's `PhoenixKit.Utils.RecipientLocale.global_locale/1`
plus a clause for `nil`, as its moduledoc says. `alerts.ex` still calls core's
function directly, so the module reduces a locale in two ways. They give the
same answer for every string, and core's function exists at the 3.12.0 floor,
so `base/1` could delegate to it, or `alerts.ex` could call `Locale.base/1`.

Not changed. The author's own review raised it and chose to keep the copy and
name its origin; the two cannot disagree today, and `locale_test.exs` pins the
behaviour.

### 4. [NITPICK] `concurrency_test.exs` was not in the formatter's layout — fixed

Not from this PR (the file is the same on `main`, and the PR's notes mention
it). `mix precommit` begins with `mix format`, which rewrites one call in that
file on every run and leaves the tree dirty. The reformatted file is committed
here so the gate leaves a clean tree.

---

## Checked and correct

- **Core already hands the module a base language on the web.**
  `PhoenixKitWeb.Users.Auth.put_gettext_locale/2` installs
  `RecipientLocale.global_locale(dialect)` as the process-global locale for
  every `PhoenixKit*` LiveView, `host_live_view_locale: :leave` included
  (`kit_view?/1` matches `PhoenixKitSms.*`). So on the profile page
  `Gettext.get_locale(PhoenixKitSms.Gettext)` is already `uk`, never `uk-UA`,
  and the new `Locale.base/1` in `Verification.confirmation_text/1` is
  hardening for a caller outside the web, as the PR text says.
- **The code is sent from the LiveView process.** `ProfileLive` calls
  `Verification.request_code/3` directly, with no `start_async` or task, so the
  locale in the process dictionary is the page's.
- **Every other text for a person:** the summary takes
  `RecipientLocale.for_rendering/1` (never `nil`) through `Locale.base/1`; the
  alerts use core's `in_locale/2` and `global_locale/1`; the editor note and
  the test SMS are in the operator's own locale, deliberately; the connection
  check reads `PhoenixKitWeb.Gettext`'s locale, which core's probe carries into
  its spawned process.
- **`Locale.base/1`** gives the answer of the three private functions it
  replaces for every well-formed code. It adds lower-casing where two of them
  lacked it, and a code with an empty base (`""`, `"-UA"`) now reads as English
  in all three places.
- **The catalogues, mechanically:** six files with 236 entries each, in the
  template's order and with the template's `#:` references, so
  `mix gettext.extract --merge` changes nothing. Headers: `nplurals=2; n != 1`
  for `en`, `et` and `de`; `n>1` for `fr`; the three Slavic forms for `ru` and
  `uk`. No fuzzy or obsolete entry, no leading or trailing space, no
  non-breaking or zero-width character, no curly apostrophe, no Russian-only
  letter in `uk` and no Ukrainian-only one in `ru`. End punctuation matches
  the English text except in the two labels that end in a status badge or a
  code ("The message is", "… Your code is"), where a colon is right.
- **Words the code builds into a sentence** agree with their noun in French:
  the connection states (`connectée`, `non choisie`, `inconnue`) with
  "Connexion", `activées` / `désactivées` with "Heures de travail", and
  `non défini` with "fuseau horaire".
- **The msgid merge.** "Write the number with the country code, like …" is
  used by the profile page and the settings page; the old "for example" msgid
  is gone from the template and from all six catalogues. The hint "With the
  country code, for example …" is a different text and stays.
- **`en` was already filled** with copies of its msgids on `main` (all but
  two); the PR completes it, tests it and corrects `AGENTS.md`, which still
  said the file was empty.
- **GSM-7.** The German and French code, summary, test body and alert texts
  hold only GSM-7 characters (`ä ö ü ß é` are in the basic set; French uses a
  plain space before the colon). `uk` and `ru` are UCS-2, as before.
- **The SMS bodies the guard covers are all there are:** the three
  `PhoenixKitSms.send/3` callers with a text of the module's own are
  `verification.ex`, `release_worker.ex` and `settings_live.ex`; the
  notification channel sends the operator's wording. The alert texts can reach
  the SMS channel (#2 review, finding 2), so guarding them is right.
- **`CHANGELOG.md`** gets an Unreleased section and leaves 0.1.0 as released.
  The release commit renames it.
