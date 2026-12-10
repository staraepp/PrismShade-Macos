# Contributing to PrismShade

Thanks for helping. PrismShade is a Metal post-processing runtime, an in-game overlay and two
desktop apps for macOS, so most changes touch rendering code that is hard to test by eye. This
page says how to build, what a good change looks like and what the checks expect.

Questions and ideas are welcome on [Discord](https://discord.gg/prismshade). For a bug, open an
issue with your macOS version, your Mac's chip, what you expected, what happened and the session
log if you have one. Do not post logs that contain personal paths or account names.

## Before you start

Read these first. They are short compared to the code they explain.

- [docs/PLAYBOOK.md](docs/PLAYBOOK.md) is the source of truth for verified behavior. A change
  must preserve what it records.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) describes how the pieces fit.
- [docs/OPERATIONS.md](docs/OPERATIONS.md) covers builds, signing, launching and verification.
- [AGENTS.md](AGENTS.md) holds the repository rules and architecture constraints that apply to
  people as much as to tools.

For a large change, open an issue or ask on Discord first so the approach is agreed before you
write it.

## Set up

You need macOS 14 or newer on Apple silicon or Intel, Xcode with the Metal toolchain, CMake 3.28
or newer and Python 3. The launcher and the Games app also need Node.js and Rust (through
rustup). Dear ImGui and the other dependencies are vendored.

```bash
./tools/psdev build
./tools/psdev test
PS_PROFILE=strict ./tools/psdev verify
```

Build output goes under `out/<profile>/` and is never committed. Say plainly in your pull request what you could and could not run.

## Making a change

1. Fork the repository and branch from `main`. Use a short name that says what the branch does.
2. Keep each commit to one reason. Do not mix a rename with a behavior change.
3. Add or update tests with the change. A check needs a positive control. A test that only proves
   "no error" has not shown that the code did anything.
4. Run `PS_PROFILE=strict ./tools/psdev verify` and fix what it reports. CI runs the same gate on
   every push and pull request.
5. Update the docs that describe the behavior you changed.
6. Open a pull request. Say what changed and why, how you tested it, and what you could not test.

## Code style

- Match the indentation of the file you edit. New files use three spaces.
- Use double quotes for strings unless the language or formatter requires otherwise.
- Name the parts of a compound condition with variables that say what they mean.
- Separate logical blocks with a blank line.
- Prefer descriptive names to explanatory comments. Write a comment only for a non-obvious
  constraint or reason that will still hold next year.
- Do not use emoji or special symbols in code or comments.
- End every file with exactly one newline and no trailing blank lines.
- `.clang-format` and `.editorconfig` hold the formatting rules for C++ and Objective-C++.

## Architecture rules

These keep the engine stable and testable. Pull requests that break them will be sent back.

- `PSParams` is append-only. Never reorder, insert into, remove from or change an existing
  field. The CPU and Metal layouts stay byte-identical.
- Configurations key on stable parameter names, never on numeric slots.
- The engine API stays generic: enable, bypass, indexed reads and validated indexed or batched
  writes. Feature names do not enter it.
- UI controls go through the engine API and never touch `g_ps_params` directly.
- Effects depend only on immutable frame data, parameter snapshots, render infrastructure and
  diagnostics interfaces. Rendering never depends on a file sink.
- Keep the render order, reversed-Z handling, MSAA resolve behavior and once-per-present effect
  caching that the playbook describes.
- A normal Roblox launch stays vanilla. Injection happens only through explicit tooling.
- Do not add fog.

## Documentation

- `README.md` is for onboarding and the source map.
- `docs/adr/` holds architecture decisions. Add a new numbered record to change a decision. Do
  not edit an old one to say something different.
- `docs/archive/` holds finished plans and historical notes. Mark anything archived clearly.
- `tools/verify_repository.py` checks that active documents and CMake sources stay in step. If
  you add a source file, add it to the CMake target.

## Dependencies and licences

PrismShade is licensed under the GNU GPL version 3 (see [LICENSE](LICENSE)). By contributing you
agree that your work is released under the same licence.

Only add a third-party source you may redistribute under a compatible licence. Put it under
`third_party/` with its licence and a `PATCHES.md` that lists every local edit, and add it to
[docs/REFERENCES.md](docs/REFERENCES.md). Do not commit shader packs or assets whose licence
forbids redistribution.

## What not to commit

- Build products, generated files and anything under `out/`.
- Secrets, tokens, signing identities or personal data, including home folder paths in logs.
- Editor, assistant or machine-specific configuration.
