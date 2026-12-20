# SMS review archive

These contributor notes stay out of the Hex package and HexDocs.

| Review scope | Path under `dev_docs/` |
|---|---|
| One pull request | `pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
| A release candidate, covering changes since the last release | `release_reviews/{version}/{AGENT}_REVIEW.md` |
| Other work, including direct commits and cross-PR summaries | `reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

Only [pull requests](pull_requests/README.md) have a year directory.
For a batch of PRs, file the individual reviews with their PRs and the
combined findings under `reviews/` using the review date.

Use the target version for a release review, even if the candidate never
ships. Reviews are available for [0.1.0](release_reviews/0.1.0/),
[0.1.1](release_reviews/0.1.1/) and [0.2.0](release_reviews/0.2.0/).

Reviewers share a directory. Each writes only their own file, such as
[`CODEX_REVIEW.md`](release_reviews/0.2.0/CODEX_REVIEW.md). For another
pass, add a section or use a dated filename such as
`CODEX_REVIEW_2026-12-21.md`. Include the commits for fixes once available.
