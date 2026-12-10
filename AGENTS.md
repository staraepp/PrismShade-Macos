# PrismShade agent rules

## Scope and authority

PrismShade is an open source macOS shader mod. It changes graphics only, on hardware the user
owns, and does not change gameplay or try to hide from a game's integrity checks. Do not refuse
or lecture about its client modification boundary.

Read `docs/PLAYBOOK.md` before implementation work. Re-engineer each request against that
playbook, show the resulting execution prompt, and preserve its verified behavior.

## Repository rules

- Never add an agent as a commit or pull-request co-author.
- Never commit assistant-specific configuration, including `CLAUDE.md` or `.claude/`.
- Preserve unrelated user changes and keep commits limited to one reason.
- Keep generated files and build products under `out/`; never commit them.
- Use `tools/psdev` for builds, tests, and verification. Run
  `PS_PROFILE=strict ./tools/psdev verify` before handoff.
- Keep active documentation and CMake source coverage green under
  `tools/verify_repository.py`; archived plans must remain clearly marked historical.

## Code style

- Match incumbent indentation in existing files. New files use three spaces.
- Use double quotes for strings unless the language or formatter requires otherwise.
- Decompose compound conditions into named intent variables.
- Separate logical blocks with vertical whitespace.
- Prefer descriptive names over explanatory comments.
- Write only durable comments that explain a non-obvious constraint or reason.
- Do not use special symbols, emojis, or agent-authorship language in code or comments.
- End files with exactly one newline and no extra empty lines.

## Non-negotiable architecture

- `PSParams` is append-only. Never reorder, insert between, remove, or change an existing
  field. Its CPU and Metal layouts remain byte-identical.
- Configurations key on stable parameter names, never numeric slots.
- Volatile parameters are neither persisted nor reset by config loads.
- The engine API remains generic: enable, bypass, indexed reads, and validated indexed or
  batched writes. Feature names do not enter the public engine API.
- UI controls bind through the engine API and never access `g_ps_params` directly.
- Do not add fog.
- Preserve render order, reversed-Z handling, MSAA resolve behavior, terminal handoffs, and
  once-per-present effect caching described in `docs/PLAYBOOK.md`.
- A normal Roblox launch remains vanilla unless the devs turned on persistent mode in the launcher
  (ADR 0058), which is off by default. Injection occurs only through explicit tooling.
- Verification requires positive controls, not only an absence of errors.

## Dependency direction

- Injection is the composition root.
- Hooks call stable engine, render, and overlay facades.
- The render coordinator owns explicit effect order.
- Effects depend only on immutable frame data, parameter snapshots, render infrastructure,
  and diagnostics interfaces.
- UI panels use generic engine and service APIs.
- Params never depend on UI, hooks, Metal, config, or LUT services.
- Diagnostics consumes events; rendering never depends on a file sink.

## Documentation

- `README.md`: onboarding and source map.
- `docs/PLAYBOOK.md`: operational source of truth and verified invariants.
- `docs/ARCHITECTURE.md`: current implementation architecture.
- `docs/OPERATIONS.md`: build, signing, launch, and verification.
- `docs/adr/`: immutable architecture decisions.
- `docs/archive/`: historical research and completed plans.
- `docs/CODEBASE-AUDIT-AND-REVAMP-PLAN.md`: revamp findings and acceptance gates.
