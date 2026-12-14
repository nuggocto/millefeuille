## Skills

- Use the `zig` skill for project work.
- Use the `unslop` skill for all writing.

## Project

- `PROJECT.md` is the specification. Its "Durability and storage invariants" are
  requirements, not suggestions. Read the relevant section before changing
  behavior.
- Change `PROJECT.md` only when the user agrees to change the plan.

## Branches, commits and PRs

- `shrek` is the permanent default and production branch. Never rename or replace it.
- Use any character name from Shrek for branch and PR names.
- If no PR is requested, work directly on `shrek`.
- If a PR is requested, create a task branch from `shrek`, check that the PR includes no unrelated commits, and clean up all task branches once merged or abandoned.
- Do not commit, push, open, or merge a PR unless requested.
- Never refer to work by its roadmap label in commit messages, PR titles or
  descriptions, or code comments. The roadmap in `PROJECT.md` labels phases
  with numbers and planned versions ("Phase 2", "the `0.0.2` work"). Those
  labels mean nothing to someone reading the history or the code. Describe
  the change or the missing behavior instead. Release versions are fine in
  release commits and the changelog.
- Use conventional commit messages and PR titles: `fix: summary` or `fix(scope): summary`. Valid types are `feat`, `fix`, `docs`, `chore`, `refactor`, and `test`. Use the affected package or area as the scope when helpful.

## General Principles

- If the repo uses `docs/book.md`, update it when a completed change alters
  behavior, architecture, setup, or operation, if there's no `book.md`, create it.
- Explain significant changes and tradeoffs. Use `explaining-code` when useful
  and `show-me` when a diagram would help.
- Skip routine tool use, dead ends, and trivial edits in the write-up. Report
  failed checks that affect confidence in the result.
- Add a decision record for significant architectural decisions as
  `docs/decisions/NNNN-short-title.md`, numbered in order.
- Preserve user work and avoid unrelated edits.
- Prefer straightforward code and avoid premature abstractions.
- Extract functions when they clarify responsibility, isolate side effects,
  or remove meaningful duplication.
- Do not split code merely to reduce function length.
- Never write any comments in the code, including Zig `///` and `//!` doc comments (this overrides the `zig` skill's doc-comment guidance). The human will review the code and write any comments themselves. If you change any code that invalidates an existing comment, prefix the comment with `// TODO-UPDATE-COMMENT: Reason\n// ---`.
- Before adding complexity for a speculative or vanishingly unlikely race or security edge case, explain the concrete failure mode, likelihood, and complexity cost to the user and get their buy-in. Do not silently expand scope for theoretical robustness.
- Stop every server, app, and display you start before you finish. Never
  detach them (`setsid`, `nohup`, `disown`) so they outlive your session. If
  one stops while you work, including because the user stopped it, ask before
  starting it again. Use the kick cli for handling all of that.
- Run `zig fmt` and keep code readable and breathable: use single blank lines between logical steps inside functions (respecting `zig fmt`) and keep types and blocks clear for ZLS.

## Testing

- Only add a test if its failure would tell you something is actually broken.
  Assertions on styling values, colors, or internal structure fail on harmless
  changes and pass on real bugs, so leave them out.
- Test actual implementation, do not duplicate logic into tests.

## Deterministic Simulation Testing (DST)

- Prefer pure, deterministic core logic.
- Abstract all I/O, time, network, randomness, and scheduling behind interfaces.
- Make the real code runnable inside a seeded simulator.
- Design so any bug found with a seed can be perfectly replayed.

## Project workflow

- Toolchain: Zig `0.17.1` on Linux `x86_64`
- Install dependencies: none for the local engine (`zig build` fetches `build.zig.zon` packages automatically once added)
- Check formatting and lint: `zig fmt --check .` (format with `zig fmt .`)
- Check types: `zig build check`
- Run tests: `zig build test` (plus `zig build test -Doptimize=safe` for safety-checked optimized runs)
- Build: `zig build` (and `zig build -Doptimize=safe` for release-safe builds)

- Run the checks relevant to the change.
- Report which checks passed, failed, or were not run.
- Do not claim something works unless it was verified.
