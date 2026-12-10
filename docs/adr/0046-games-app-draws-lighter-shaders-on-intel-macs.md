# ADR 0046: The games app draws lighter shaders on Intel Macs

Status: accepted

Date: 2026-10-10

## Context

[ADR 0039](0039-games-app-uses-shader-and-element-libraries.md) gave the games app a moving
shader backdrop and a shader banner for each game. Those cost little on Apple Silicon but share
the chip's budget on Intel Macs with integrated graphics, where the game itself needs the GPU.
The app has not been run on Intel hardware.

## Decision

- The app reads the processor name with `sysctl machdep.cpu.brand_string` at run time and
  reports `intelMac` in `app_info`. It does not use the build architecture, so the Apple slice of
  the universal app running on an Intel Mac and the Intel slice agree.
- A Mac with no settings file starts with `animatedBackground` off when it is an Intel Mac.
  Existing settings files are not changed, and the toggle in Settings turns the backdrop back on.
- On an Intel Mac every shader draws at 40 percent of the normal pixel budget and moves at 60
  percent of the normal speed. Interface animations from Motion are unchanged.
- The browser preview takes `?intel` to show the Intel path.

## Consequences

- The first-run default differs by machine, so a Settings file copied between an Intel Mac and an
  Apple Silicon Mac keeps its own value.
- The numbers are estimates. They have not been measured on an Intel GPU, and the devs' Intel Mac
  should confirm the library and a game page feel smooth.
