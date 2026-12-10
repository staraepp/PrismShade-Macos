# dyld-insert loader signing notes

These notes cover the `dyld-insert` loader only. The loader contract and the list of
alternatives live in [../README.md](../README.md). `tools/psdev loader prepare` runs
`resign.sh` from this directory when `dyld-insert` is the selected loader.

Personal research build. Loading a custom dylib into the Roblox Player on this
machine via `DYLD_INSERT_LIBRARIES`. All measured on macOS 26.3 (25D125),
Apple Silicon, arm64 single-arch, Xcode SDK 26.4.

## Result

Injection **works**. The constructor writes its positive control to
`/tmp/prismshade_scene.txt`. A successful run contains the load banner followed by the
layer-hook control, for example:

    PrismShade 0.1.0 revision=<git-revision> profile=strict loaded pid=17407
    nextDrawable hook installed (displaySyncHook:1 mode:default probe:0)

The crash handler can inherit the insertion environment and write another constructor banner.
`build/dev-run.sh` therefore accepts only the banner containing the exact player PID it
launched.

## Recommended re-sign approach: ad-hoc, hardened runtime DROPPED

Two candidates were considered:

- **(a) Keep hardened runtime, add `disable-library-validation`.** Rejected.
  Library validation would be off, so the foreign dylib could load — but this
  alone does **not** get `DYLD_INSERT_LIBRARIES` honored. dyld/AMFI prunes
  `DYLD_*` env vars for a *restricted* main executable, and a Developer-ID +
  hardened binary with no `get-task-allow` is restricted. You would still need
  `get-task-allow` (which itself neutralizes most of the hardened runtime's
  point), so keeping the runtime buys nothing.

- **(b) Ad-hoc re-sign, drop the hardened runtime flag.** Recommended, and what
  `resign.sh` does. Dropping the runtime (signing without `--options runtime`)
  removes the library-validation gate wholesale, and re-signing ad-hoc with
  `get-task-allow` makes the process non-restricted so `DYLD_*` survives. This
  is the minimal combination that actually launches and injects.

The entitlements plist (`entitlements.plist`) keeps Roblox's original three
(`disable-executable-page-protection`, `device.audio-input`, `device.camera`)
and adds three levers:

- `com.apple.security.get-task-allow` — marks the process debuggable, which is
  what lets dyld/AMFI keep `DYLD_INSERT_LIBRARIES` instead of pruning it.
- `com.apple.security.cs.allow-dyld-environment-variables` — explicit belt-and-
  suspenders for the same behavior.
- `com.apple.security.cs.disable-library-validation` — explicit; redundant once
  the runtime flag is gone, but harmless and self-documenting.

After re-signing, the main binary reads `flags=0x2(adhoc)` with **no** `runtime`
bit and `TeamIdentifier=not set`, versus the original `flags=0x10000(runtime)`,
`Developer ID Application: Roblox Corporation (2CFABCH843)`.

## Inside-out signing order

codesign must seal nested Mach-O before the container, so `resign.sh` signs in
this order:

1. `Contents/MacOS/libmimalloc.3.dylib` (loaded via `@rpath` at launch — it is
   in the initial dyld closure, so its seal must be valid).
2. `Contents/MacOS/RobloxCrashHandler`.
3. Embedded `RobloxMenuBar.app` and `RobloxPlayerInstaller.app` (each one's
   inner executables, then the bundle).
4. The whole `Roblox.app` bundle last, with the entitlements plist. Signing the
   bundle (not the bare executable) is what applies the seal + entitlements to
   the designated main executable `RobloxPlayer`.

Exact invocations:

    # nested (no entitlements, no runtime)
    codesign --force --sign - --timestamp=none <nested-macho>

    # bundle (entitlements, no runtime)
    codesign --force --sign - --entitlements entitlements.plist \
       --timestamp=none /Applications/Roblox.app

## The `ClientSettings` trap

`Contents/MacOS/ClientSettings/ClientAppSettings.json` is a runtime-generated
FastFlags dir. codesign refuses to seal a bundle that has a non-Mach-O file
inside `Contents/MacOS/`, and aborts the **entire** bundle sign with:

    code object is not signed at all
    In subcomponent: .../Contents/MacOS/ClientSettings/ClientAppSettings.json

When this happens codesign leaves the *original* signature in place — the
re-sign silently no-ops and injection then fails because the runtime flag is
still set. `resign.sh` moves any such dir aside (into a mktemp dir), signs, then
moves it back. The kernel loader validates only the main executable's own CD
hash at launch, **not** the bundle resource seal, so the non-deep seal that
results is fine for direct `exec` launch. `codesign --verify --deep` will report
"a sealed resource is missing or invalid" afterward — that is expected and does
not block launch.

## Re-exec / env-drop finding

RobloxPlayer's binary contains `posix_spawn*`, `setRelaunchOnQuit:`, and
`Relaunch*` machinery. The `Relaunch` path is an **on-quit** relaunch (returning
to a game), not a startup re-exec, so it does not affect first launch.

Empirically, direct launch preserves `DYLD_INSERT_LIBRARIES` in the player and inherited
helper environments. The runner binds its load control to the exact launched player PID, then
checks the hook, executable identity, and sustained liveness independently. If a future client
changes that topology, one of those controls fails instead of accepting a helper process.

## Launch

Launch the Mach-O directly, **not** via `open` or the `roblox-player://` URL —
those route through LaunchServices and would not carry our env var. `launch.sh`
does:

    DYLD_INSERT_LIBRARIES=<dylib> exec /Applications/Roblox.app/Contents/MacOS/RobloxPlayer "$@"

Normal game-join launch args (the ones the URL handler would pass) can be
appended after the binary path.

## Why `disable-executable-page-protection` already being present helps

The original bundle already ships `com.apple.security.cs.disable-executable-page-protection`.
That entitlement disables the hardened-runtime W^X enforcement, meaning pages
can be simultaneously writable and executable. For a Metal-hooking payload that
patches function prologues or builds trampolines at runtime, this removes the
need to `mprotect`/`vm_protect` dance around W^X (or to fail under it). It is
preserved verbatim in `entitlements.plist`, so the hooking layer inherits it.

## SIP interactions

SIP is **enabled**, but it does not matter here: SIP protects Apple-platform
binaries under `/System`, `/usr` (not `/usr/local`), etc. `/Applications/Roblox.app`
is third-party and unprotected, so it can be re-signed in place with no SIP
override. dyld only prunes `DYLD_*` for SIP-protected/platform binaries, which
Roblox is not; the pruning we had to defeat came from the hardened-runtime
restriction, not SIP. No `csrutil disable` is needed or wanted.

There is no quarantine xattr on the bundle and no `open`/LaunchServices step, so
Gatekeeper/`spctl` assessment never runs against our ad-hoc signature. (If a
future copy of the bundle picked up a `com.apple.quarantine` xattr, clear it
with `xattr -dr com.apple.quarantine /Applications/Roblox.app`.)

## Persistent mode

`persist` keeps the runtime in a Roblox opened any other way (ADR 0058). `loadcmd.pl` writes one
`LC_LOAD_WEAK_DYLIB` naming the staged runtime into the zero padding after RobloxPlayer's load
commands, which is 176 bytes in 0.743.0.7431134 (`loadcmd.pl info <binary>` prints it). The
command is weak, so dyld skips a missing file and Roblox starts without PrismShade; a strong
command (`LC_LOAD_DYLIB`) would stop the process, which the check in
`tests/loaders/loadcmd_check.sh` shows. Nothing is moved, so the signature is the only thing the
edit breaks, and `loader.sh` signs a copy first:

1. prepare, when the client is not prepared (the steps above);
2. `cp -c` a copy of RobloxPlayer beside it, add the command to the copy;
3. sign the copy ad hoc with `entitlements.plist` and the original identifier;
4. `mv` the copy over RobloxPlayer, one atomic rename;
5. `resign.sh` again, to seal the bundle around the new executable.

A failure before step 4 leaves the client as it was; a failure at step 5 leaves a player with a
valid ad hoc signature. The load command needs the same signing as the inserted library: with
the hardened runtime off there is no library validation, so the ad hoc runtime loads. Opening
the player with the launcher's `DYLD_INSERT_LIBRARIES` as well loads the runtime once, because
both name the same file.

## Redo after a Roblox update

The updater overwrites the bundle and restores the original Developer-ID
hardened signature. After any update, just re-run:

    ./tools/psdev loader prepare
    ./tools/psdev run

`tools/psdev run` also prepares the client automatically when `loader.sh status` reports
that the hardened signature came back. `resign.sh` is idempotent and always operates on `${ROBLOX_APP:-/Applications/Roblox.app}`.
Rebuild the dylib only if the shader or the payload sources changed:

    PS_PROFILE=strict tools/psdev verify
    codesign -f -s - out/strict/artifacts/PrismShade.dylib

The inserted dylib is itself ad-hoc signed; with library validation off on the
re-signed host it does not need to match Roblox's team.
