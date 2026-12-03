# Merge rules (#130)

`sf-ship` merges on its own only when the base branch's `shinstack-mode` allows it, CLAUDE.md on
the base declares `factory-merge-target: dev`, and no gate holds the PR. The new checks can only
hold a PR; none of them allows a merge the mode refuses.

- **Why a declaration, not a default:** the factory can't tell from a repo whether a merge reaches
  prod. Missing, misspelled or repeated lines hold, as does `prod`.
- **Why paths:** a script can check which files changed. It can't tell a weaker CI change from a
  stronger one, so every change under `.github/`, and to lefthook, husky, pre-commit or gitleaks config,
  holds. Removed or moved test files hold; edited ones, and test commands such as `package.json` scripts, don't, and are left to
  review and verify. Database migrations run in dev.
- **Not visible from paths:** new spending outside infra files, deleting real data from application
  code, and a test weakened in place.
- **Where the lists live:** `lib/merge-gates` (all repos) plus the base branch's
  `.github/factory-merge-gates` (one repo's own, such as its merge checks). Neither is read from the PR.
- **Approval:** the owner runs the pinned `gh pr merge` command in the issue comment. A label would
  not do: a worker's `gh` token can remove it.
- **Auto-readied issues (#159):** park at moderate or high risk, or on a risky path, even when
  everything above allows the merge. See `auto-ready.md`.
