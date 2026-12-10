# PR #2 · Tell watchers when the site's SMS stop going out

Reviewed on 2026-12-10 by Codex (GPT-6). Author: Tymofii Shapovalov. Merged head: `00f858f3dbc67e905e41b6f82c01d660e23b0029`.

## Verdict

Keep the merged watcher feature with the callback fix below. The alert code already handles recipient selection, localization, and daily deduplication. One delivery path missed that code entirely.

## Findings

- **BUG - MEDIUM** · A Twilio account failure raised an alert when the initial send was refused. If Twilio accepted the message and subsequently reported the same class of failure in a status callback, the webhook recorded the failure but never told the watchers. The webhook now passes account failures to the existing daily alert after the status advances. A signed callback regression in `web/webhook_test.exs` reports error 30002, replays the callback, and verifies a single account-failure activity and a single watcher notification.

## Checked and correct

The account alert uses the existing per-kind UTC-day lock. A replay that leaves the message status unchanged skips the failure hook. The integration suite also covers owner fallback, inactive recipients, muted notification types, localized text and links, and failure isolation across watchers.

The previously documented recipient-policy question remains open. Selection requires SMS permission for a new watcher, while delivery continues to include a previously selected active user after a role change.
