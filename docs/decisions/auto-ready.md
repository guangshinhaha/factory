# Auto-ready (#159)

In a repo whose CLAUDE.md on the default branch has exactly one `factory-auto-ready: true`
line, the factory may label an issue `ready` without the owner. `bin/sf-autoready` holds every
rule; the triage batch only proposes rows to it. `sf-ship` parks the risky merges.

- **Which lines count:** `auto_ready_settings` in `lib/factory.sh` alone decides. Lines inside
  code fences or `<!-- -->` comments (one line or several) don't count. `sf-autoready` reads the
  setting through it. `sf-ship` holds a PR that changes its output, so a PR can't opt the repo in
  by moving a fence or a comment marker.

- **Why a gate script:** triage is a model reading prose. A refusal that must hold (an outside
  author, a cap, the kill switch) needs a test, so it lives in a script.
- **Public and internal repos (the owner's call, 2026-12-10):** agents file issues with the owner's
  token, so `author_association` is OWNER for their issues too, and in a public repo anyone can file,
  so an agent can copy a stranger's text into an issue of its own. Nothing yet marks the issues
  agents file (#177), so such an issue is indistinguishable from one the owner wrote. The owner chose
  to accept that gap and turn the public clause of rule 3 on: the issue's author must be OWNER, it
  must carry no factory follow-up marker (an unreadable one counts), and its Done when and any open
  calls must be the owner's, never drafted or decided by the factory. The other limits still hold:
  the opt-in line, the caps, the kill switch, and `sf-ship` parking moderate and high risk or
  risky-path PRs. What the gap still allows: a plainly low-risk issue with a copied stranger's text,
  filed by an agent, can be readied and merged without the owner. #177 closes it. In a private repo a
  follow-up qualifies only when N was readied by the owner.
- **A factory-drafted Done when:** the owner's decision of 2026-12-03, amending rule 2. The
  drafted text, the decided picks and the issue are scanned for what #129 says still waits
  (spending or credentials, prod deploys, deleting or migrating real data, weakening tests or CI,
  merge checks). **The scan is best effort.** It matches common wording and some rewordings, and
  it will miss others. Triage's own rule, to run nothing for a row with such a call, is the main
  guard. A false match only means the owner is asked.
- **Caps:** 1 in flight and 3 auto-ready markers per 24 hours, both read from GitHub. In flight
  means an open issue, not in `icebox`, that is labelled `auto-readied`, or labelled `ready` and
  named by an auto-ready marker. Triage's `unready` removes both labels, which frees the slot. `ready` posts the marker before it labels, so a crash midway
  uses up a cap instead of exceeding it.
- **Kill switch:** any open issue labelled `auto-ready-off`, or removing the opt-in line. An open
  `needs-shin` issue that was auto-readied (by its label or a marker) also turns it off until the
  owner clears it.
- **Why sf-ship reads the label event, not the label:** a worker's `gh` token can remove a label.
  The timeline keeps the `labeled` event after the label is removed (checked read-only on
  desktop-ai-companion#165, govapps#345 and sf-scratch-7#2: `labeled ready` stays after
  `unlabeled ready`). The event's actor is always the owner's account, so the actor proves
  nothing. Not checked: whether the event survives deleting the label from the repo. The current
  label and the auto-ready marker count too, so all three must be gone to escape the park.
- **What parks:** an issue that was ever auto-readied merges on its own only when at least one
  source says risk none or low and none says more. The sources are its `risk:` labels now or ever,
  the PR's `risk:` labels and every intake tier. No changed path may match the base's
  `.github/gantry-risky-paths`, read as gantry reads it: a leading `/` is dropped, a glob with no
  `/` matches at any depth, a middle `/**/` may span no folder, and `[` and `]` are literal.
  sf-ship's match is broader in places (its `*` crosses `/`), which only parks more. A PR that changes the `factory-auto-ready` line in CLAUDE.md waits
  for the owner, as one that changes `shinstack-mode` or `factory-merge-target` does. Otherwise the owner gets the usual pinned merge command.
