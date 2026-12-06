# AGENTS.md - Project preferences for isocity

## Project

- Ruby CLI application to create and modify video game city maps from
  real cities.

## Testing

- Use rspec and simplecov.

## Version control

- Git is used normally on this project. Commit each feature or meaningful
  chunk of work as soon as it is verified ("committing features ASAP").
- Commits are prepared only when the user instructs you to: do not commit
  on your own initiative once work is verified. When instructed, commit
  promptly rather than batching work into larger commits.

## Logbook

- Session history lives in `logbook/`. 
  One append-only file per session: `ISC-NNN.md`, next free number after
  the highest existing entry.
- An index file (ISC-index.md) is maintained to support progressive
  discovery of the project history. One-line MD link per logbook entry:
  `[Session 4: Security-hardened sanitizer with explicit suspicion](ISC-0004.md)`
- Entries are written at the end of a session (or a meaningful chunk of
  work) when the user asks, with sections: Summary, What was done,
  Discoveries, Mistakes, Decisions and arbitration, Open items.
- The Summary states the outcome only; do not record that the test suite,
  linter or bundle-audit passed, that is implied by the workflow.
- Sections with nothing of note are omitted entirely, headline included.
- The `Open items` section is for non-blocking points to consider about
  things that surfaced during the development of the last features. Do not
  use it for pending workflow actions — especially never mention that the
  commit or push is still pending.
- Do not list the tracker's remaining open issues in logbook entries;
  the tracker is the source of truth for that.
- Never edit a closed past entry.
- The logbook entry is committed as part of the same commit as the work
  it describes, not as a separate follow-up commit.

## GitHub issues

- A commit that fixes an issue must mention `closes #n` in its message
  (e.g. `closes #1`) so GitHub links the commit to the issue.
- When an issue is fixed, close it with `gh issue close` (reason
  completed) and a short comment referencing the fixing commit.
- Closing comments are prefixed with the robot head emoji (🤖).

## Code style

- Prefer a spec-first (red/green) approach for bug fixes: add the failing
  spec, Stop and ask the user to review the proposed interface as exercised
  by the spec. Then fix the code.
- In specs, express setup preconditions, given "the world is in the state this
  test needs", when "I take this action", then "this should happen" with `expect`s
  for the behavior under test. Use the `bdd` gem.
- Use standardrb as a linter.

## Security

- Security is the number one priority. Every feature implementation must
  be shaped from the perspective of the risk of introducing a vulnerabilty.
- Run bundle-audit before committing.
- Favor the use of the Ruby Standard Library to mitigate supply chain risks.
