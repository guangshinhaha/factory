# Auto-ready (#159)

In a repo whose CLAUDE.md on the default branch has exactly one `factory-auto-ready: true` line,
the factory may label an issue `ready` without the owner. `bin/sf-autoready` holds every rule;
the triage batch only proposes rows to it. `sf-ship` parks the risky merges.

- **Why a gate script:** triage is a model reading prose. A refusal that must hold (an outside
  author, a cap, the kill switch) needs a test, so it lives in a script.
- **Why the owner's author association, and why public repos are stricter:** a station files
  issues with the owner's token, so `author_association` is OWNER for its follow-ups too. In a
  public repo anyone can file, and an agent can copy a stranger's text into a follow-up. So a body
  marker `<!-- factory:{"kind":"follow-up","parent":N} -->` refuses there, and a private repo
  accepts one only when N was readied by the owner. An OWNER issue an agent filed without that
  marker looks like the owner's own: this is a known gap. Nothing writes the marker yet.
- **Why a factory-drafted Done when only in private repos:** the owner's decision of 2026-12-03,
  amending rule 2. The drafted text, the decided picks and the issue are scanned for what #129
  says still waits (spending or credentials, prod deploys, deleting or migrating real data,
  weakening tests or CI, merge checks). The scan is broad on purpose: a false match only means
  the owner is asked.
- **Caps:** 1 in flight (open `auto-readied` issues not in `icebox`) and 3 auto-ready markers per
  24 hours, both read from GitHub. `ready` posts the marker before it labels, so a crash midway
  uses up a cap instead of exceeding it.
- **Kill switch:** any open issue labelled `auto-ready-off`, or removing the opt-in line. An open
  issue labelled `auto-readied` and `needs-shin` also turns it off until the owner clears it.
- **Why sf-ship reads the label event, not the label:** a worker's `gh` token can remove a label.
  The timeline keeps the `labeled` event after the label is removed (checked read-only on
  desktop-ai-companion#165, govapps#345 and sf-scratch-7#2: `labeled ready` stays after
  `unlabeled ready`). The event's actor is always the owner's account, so the actor proves
  nothing. Not checked: whether the event survives deleting the label from the repo. The current
  label and the auto-ready marker count too, so all three must be gone to escape the park.
- **What parks:** an issue that was ever auto-readied merges on its own only when at least one
  source says risk none or low and none says more. The sources are its `risk:` labels now or ever,
  the PR's `risk:` labels and every intake tier. No changed path may match the base's
  `.github/gantry-risky-paths`. Otherwise the owner gets the usual pinned merge command.
