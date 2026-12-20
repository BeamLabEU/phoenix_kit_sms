# PhoenixKitSms 0.2.0 prepublication review

On 2026-12-20, Codex reviewed the candidate at `2ddfcbc` and tested the
corrections in [3bee7ef](https://github.com/BeamLabEU/phoenix_kit_sms/commit/3bee7eff798fbedc0c245f658b5212636ae7b5ab).
The corrected candidate passed the release checks and is ready for Hex.

The [Hex release history](https://hex.pm/packages/phoenix_kit_sms/versions)
listed only 0.1.0. Its published `lib` and `priv` directories matched the
0.1.0 tag. The review therefore covered both the language changes prepared
for 0.1.1 and the move to PhoenixKit 3.13.0. The changelog now groups those
changes under 0.2.0.

## Findings and corrections

The original 907 tests passed. Six regression checks failed before the
corrections and passed afterwards.

| Severity | Finding | Correction |
| --- | --- | --- |
| BUG - MEDIUM | A spaced trunk prefix such as `( 0 )` silently added a digit to an international number. | `Phone.normalize/1` rejects it, including nonbreaking spaces. |
| BUG - MEDIUM | A whitespace-only Twilio ID marked a message sent and could prevent a later callback from matching. | A blank ID leaves the send outcome unknown. A duplicate job makes no second request. Callbacks with a blank ID or status are ignored. |
| BUG - MEDIUM | Zero and negative segment counts overwrote estimates. A count outside PostgreSQL's integer range could prevent the SID from being saved. | The provider accepts only positive counts that fit the column, for both JSON integers and strings. |
| BUG - MEDIUM | Removing an oversized URL appended three dots even if nothing else remained. A link-only notification could cost a paid SMS. | `Text.fit/2` checks the remaining text again. An empty notification queues nothing. |
| IMPROVEMENT - MEDIUM | Installation omitted connection selection, and the upgrade instructions assumed the host's dependency requirements already allowed both new versions. | The README now covers Igniter, connection selection, the callback query parameter and upgrading from 0.1.0. |

## Verification

- Elixir 1.19.6, OTP 28, PhoenixKit 3.13.0 from Hex.
- In a scratch PostgreSQL database, core advanced from V239 to V241 with
  SMS V1 installed. A test message survived unchanged. The SMS migration
  file matched the published 0.1.0 file.
- `PGPOOL=8 mix test --max-cases 6` passed all 910 tests on that database.
  `PK_SMS_SKIP_DB=1 mix test` passed 198 tests with 712 excluded.
- `mix precommit` passed, including Hex audit, strict Credo, Gettext, docs
  and Dialyzer with eight existing exclusions and no unused filters.
- `mix hex.build` packaged the expected 56 files. A separate production Mix
  app resolved dependencies without the repository lock. Its initial build
  reported an outdated PhoenixKit dependency, cleared by running
  `MIX_ENV=prod mix deps.compile`. The app compiled the unpacked candidate
  and verified the version, six locales, regional French summary, V1 schema
  version and corrected phone and link handling.

Twilio requests used Req.Test. Live carrier delivery and public callback
reachability remain unverified. No package or tag was published.
