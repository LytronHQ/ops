# Handoff — 2026-12-25

## State
- Latest release: v7.0.0 (2026-12-24), from the full audit: #117 and #119-#127,
  all closed after an independent check. Release notes have the v6 migration table.
- nabz pins its own tag (`deploy/ops.lock`); moving it is nabz's decision.

## Left open on purpose (all fail safe; from the reviews)
- `server.sh harden` keeps passwords on for `Match User x Address` blocks that do
  not concern the operator.
- `rotated-logs` still deletes any old `name.N` in `/var/log`.
- Not tried on real systems: `server.ps1 cleanup` under Constrained Language Mode,
  and `edge.sh` against the real Cloudflare API.
