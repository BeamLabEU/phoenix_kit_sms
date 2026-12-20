# PR #1 — Add the SMS module

[Pull request](https://github.com/BeamLabEU/phoenix_kit_sms/pull/1) ·
Tymofii Shapovalov · Merged in `15f337a`

Adds a send API, a Twilio integration, an admin log and settings, and a
notification channel with phone confirmation. The module stores messages
and provider events in its own tables. Oban workers check delivery settings
and daily caps before sending, then signed callbacks update delivery status.

Reviews by [Claude](CLAUDE_REVIEW.md) and [Codex](CODEX_REVIEW.md).
