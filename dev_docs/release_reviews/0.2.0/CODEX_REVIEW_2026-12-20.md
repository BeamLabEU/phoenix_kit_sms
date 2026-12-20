# PhoenixKitSms 0.2.0 follow-up review

**Ready for Hex based on the local checks.** Commit `ed704f0` fixes both
findings below. The review began at `0f8a989` on 2026-12-20 and covered
changes since 0.1.0, the latest version in the [Hex release history](https://hex.pm/packages/phoenix_kit_sms/versions)
at review time. The [first review](CODEX_REVIEW.md) covers the earlier
corrections in `3bee7ef`.

## BUG - MEDIUM — Oversized links could leave a punctuation-only SMS

**Fixed in `ed704f0`.** Removing an oversized URL from the rendered message
left `()` or `[]` in templates such as `({{url}})` and `[{{url}}]`. Both
reached the stubbed Twilio endpoint. A title followed by `: {{url}}` kept
the dangling colon.

[Preview and delivery](../../../lib/phoenix_kit_sms/notification_channel.ex#L155)
now share [Text.render_fitted/2](../../../lib/phoenix_kit_sms/text.ex#L111).
When the link alone exceeds 480 characters or four SMS parts, the renderer
treats it as an empty value and removes the associated template punctuation.
The wrapper cases now create no row or send job. The title survives intact.

## BUG - MEDIUM — A repeated link could be cut in the middle

**Fixed in `ed704f0`.** With the default template, a title of `Order 7` and
the same 274-character URL in both `text` and `url`, the worker sent a
partial address followed by the full address to the Twilio stub. The SMS
used four parts.

[Text.fit/2](../../../lib/phoenix_kit_sms/text.ex#L140) leaves messages
unchanged when they fit. On overflow it removes redundant copies before
shortening the remaining text. The same example now uses two parts and
contains the title and one complete address. A separate regression test
checks that a longer path sharing the URL prefix keeps its address.

## Verification

- Five new regression tests failed on `0f8a989`. A sixth caught the shared
  prefix case during implementation. All six pass in `ed704f0`. See the
  [notification tests](../../../test/phoenix_kit_sms/notification_channel_test.exs)
  and [text tests](../../../test/phoenix_kit_sms/text_test.exs).
- `PGPOOL=8 mix test --max-cases 6` passed all 916 tests on a scratch
  PostgreSQL database. `PK_SMS_SKIP_DB=1 mix test` passed 200 tests with
  716 integration tests excluded.
- `mix precommit` passed, including Hex audit, strict Credo, Gettext, docs
  and Dialyzer with eight existing exclusions and no unused filters.
  Gettext extraction updated source references only. All 237 entries
  in each of the six translations were unchanged.
- The checks used Elixir 1.19.6, OTP 28 and PhoenixKit 3.13.0. The package
  remains at 0.2.0 with the same 56 selected files and SMS schema V1.
  Twilio requests used Req.Test. Live delivery and public callback routing
  remain unverified. No publication or tagging was performed.
