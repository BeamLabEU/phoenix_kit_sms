# Pull Request Documentation

Reviews and design notes for pull requests to `phoenix_kit_sms`, kept in the
repository so they survive the hosting platform and can be searched with git.

## Layout

Every directory under a year starts with a real PR number. File release
reviews under `dev_docs/release_reviews/{version}/` and other reviews under
`dev_docs/reviews/{YYYY-MM-DD}-{topic}/`. For multiple PRs, put an individual
review with each PR and the combined summary under `dev_docs/reviews/`.
See [the review archive](../README.md) for examples.

```
dev_docs/pull_requests/
├── README.md                         # this file
└── {year}/
    └── {pr_number}-{short-slug}/     # e.g. 1-sms-module
        ├── README.md                 # required PR summary with goal, changes and implementation
        ├── {AGENT}_REVIEW.md         # one review per agent: CLAUDE_REVIEW.md, GEMINI_REVIEW.md, …
        └── FOLLOW_UP.md              # optional: what was fixed after the review, and what was not
```

- **One file per reviewer.** Each agent writes its own `{AGENT}_REVIEW.md` and
  never edits another's.
- A PR counts as reviewed by an agent once its directory holds that agent's file.
- For a repeat review, add a section to your file or write
  `{AGENT}_REVIEW_{YYYY-MM-DD}.md`. Cite the commits for fixes once available.

## A review

Header: PR title and number, date, reviewer (agent and model), author, head SHA,
status (open / merged). Then:

- **Summary and verdict.** What the PR does, what was checked end to end, and
  whether it should merge.
- **Findings**, most severe first, each with its file, what is wrong, a concrete
  failure scenario, and either the fix applied (with the test that fails
  without it) or why it is deliberately left, so the limitation is on record.
  Severities: `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`,
  `NITPICK`.
- **Checked and correct**: what was verified and holds, so the next reviewer
  does not redo it.
