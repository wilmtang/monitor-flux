# Engineering plans

## Active

- [Codebase audit remediation plan — 2026-08-11](codebase-audit-2026-08-11.md)
- [Codebase audit follow-up — 2026-10-10](codebase-audit-2026-10-10.md) — eight fixes implemented;
  physical-hardware and distribution proof remains open.
- [Codebase audit & remediation plan — 2026-10-23](codebase-audit-2026-10-23.md) — revalidated
  2026-10-24; F-01–F-08, F-11 and F-12 fixed with fake-I/O/safe-store tests (physical-hardware
  proof open). F-14–F-18 implemented with pure/safe-store tests, background `--test` captures and
  read-only AX dumps; native keyboard, VoiceOver and IME proof stays open. F-10 implemented as a
  pixel-identical render refactor (unprofiled); F-13 folded into F-15; F-09 withdrawn.

Keep a finding in the active plan until its required closing evidence is recorded in the closure
ledger. Move completed plans to `docs/archive/` rather than deleting their audit history.
