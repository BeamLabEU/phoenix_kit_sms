# PR #1 · SMS module: sending through Twilio, message log, admin pages, notification channel

Reviewed on 2026-12-10 by Codex (GPT-6). Author: Tymofii Shapovalov. Merged head: `d26468c3ef18dca5577336d01286f85211e0075e`.

## Verdict

Keep the merged module with the delivery and activity fixes below. I traced message creation through queuing, release, the provider call, and callback processing, and checked the changes against the pinned PhoenixKit dependency.

## Findings

- **BUG - HIGH** · A queued notification could reach a former phone number or go out after the recipient disabled the channel or notification type. The release worker checked the current settings when releasing held messages, but time can pass before the send job runs. The send worker now checks the current account, confirmed number, and routing before marking the message as sending. A mismatch blocks the queued row. An account lookup failure leaves it available for retry. The release and send workers share the routing rule for summaries. Three regression cases in `workers/send_worker_test.exs` change the recipient settings after enqueue and verify that the provider receives no request.
- **BUG - MEDIUM** · When the settings table became unreadable, the send worker treated the module as disabled and completed the job. The row had to wait for the sweeper. The send step now returns an error so Oban can retry. A database-backed regression takes the settings table offline after enqueue, restores it, and checks that the same row sends successfully.
- **BUG - MEDIUM** · Two number failures for the same confirmed number could produce two activity entries claiming the channel had been switched off. The update now requires an enabled channel, including when it rechecks the config under the user's row lock. `number_failure_test.exs` exercises two distinct failed messages and verifies that the activity refers to the first one.

## Checked and correct

The send worker commits the sending state before calling the provider, and an ambiguous transport failure leaves the row for reconciliation. The tests exercise duplicate jobs, callback ordering, held summaries, erasure, and concurrent cap checks. HTTP requests in these tests use the repository's Twilio stub.
