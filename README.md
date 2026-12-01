# Fan Menu

A native macOS menu bar fan controller, built for Apple Silicon and obsessed with staying small.

**372 KB app · ~15 MB memory at idle · ~3 % CPU at 1-second polling · no daemons, no launch agents, no Electron.**

Macs Fan Control is a great tool that ships a privileged daemon, a background updater and a couple of dozen megabytes to move two fans. Fan Menu does the same job from a single 372 KB binary: it reads the SMC directly, writes fan targets through an 80 KB setuid helper that exists only for the duration of each write, and gets out of the way.

<p align="center">
  <img src="docs/menu.png" width="400" alt="Fan Menu open in the menu bar">
  &nbsp;&nbsp;&nbsp;
  <img src="docs/window.png" width="500" alt="Sensor and fan window">
</p>

<p align="center">
  <img src="docs/sensors.png" width="300" alt="Sensors submenu with live values">
</p>

## Features

- **Live menu bar readout** — hottest temperature, RPM, and up to three sensors of your choice, refreshed every second — including inside an open menu.
- **Sensible sensor list** — the SMC exposes 3,400+ keys; Fan Menu walks them once, keeps the ones that carry real temperatures, and collapses families of identical sensors (100+ CPU core thermistors) into a single averaged row with the peak alongside. What you see is ten meaningful numbers, not a core dump.
- **Profiles** — Firmware automatic, Silent, Balanced, Cool, Maximum, and an editable custom curve. Every profile scales to each fan's real min/max range, and every curve is evaluated against the sensor you picked for the menu bar (remembered across launches) — pick "CPU avg" and the Balanced ramp follows CPU average; with nothing selected it tracks the hottest sensor.
- **Per-fan control** — any fan can be pinned to a fixed RPM or put on a temperature curve referenced against the hottest sensor, CPU average, GPU average or battery temperature.
- **Ramped changes** — a new target is approached at a steady rate (default: the fan's whole range in 20 s) instead of being written in one step, and taking over from the firmware starts at the speed the fan is already turning. Set **Ramp speed** to *Immediate* to get the raw one-write behaviour back. A thermal override ignores the ramp: 95 °C outranks quietness.
- **Automatic fallback, always** —
  - sensors stop reporting → fans released to the firmware,
  - another tool rewrites the targets underneath you → you are told instead of silently losing,
  - app quits or the Mac sleeps → fans returned to firmware control (synchronously, so the write cannot be cut off),
  - any sensor crosses the critical threshold (default 95 °C) → fans forced to maximum until it cools below the recovery point (default 82 °C).
- **Sensor preview window** — live values, per-fan sliders, history graph of the hottest sensor for the last six minutes.
- **The small stuff** — °F toggle, poll interval, launch at login, pause control, release-on-quit toggle.

## Install

### Homebrew (builds from source)

```sh
brew tap NanFengCheong/tap
brew install NanFengCheong/tap/fan-menu
open "$(brew --prefix)/opt/fan-menu/FanMenu.app"
```

Building from source means Gatekeeper never sees a quarantined binary. The formula prints the exact path it installed to. Grant write access once by clicking **Install write helper** in the Sensors window (a single admin dialog), or from the shell:

```sh
sudo install -m 4555 -o root -o wheel \
  "$(brew --prefix)/opt/fan-menu/FanMenu.app/Contents/Helpers/fanmenu-helper" \
  /usr/local/bin/fanmenu-helper
```

### Build from source

```sh
git clone https://github.com/NanFengCheong/mac-fan-menu
cd mac-fan-menu && ./build.sh
open build/FanMenu.app
```

Requires macOS 26+ (Apple Silicon, verified on M4 Pro) and the Xcode command line tools. Intel Macs report the same SMC keys and should work; the key-layout constants were verified on a 2024 machine and are annotated in `Sources/SMC.swift`.

## How it stays small

| | Fan Menu | Macs Fan Control |
|---|---|---|
| App on disk | 372 KB | ~15 MB |
| Memory, idle | ~15 MB | ~60–100 MB |
| Privileged component | 80 KB setuid binary, invoked per write | root daemon, resident |
| Background processes | none | launch agent + updater |

The menu bar app runs unprivileged. Every fan write is a single exec of a root-owned, mode-4555 helper that accepts only `F*nMd` (mode) and `F*nTg` (target RPM) keys, clamps values to sane ranges, and exits — there is no privileged process to keep patched.

## Menubar

```
 87° 2.4k                    ← hottest sensor, fan RPM
────────────────────────
 Profile            ▸        Silent / Balanced / Cool / Custom…
 Fan 1 — 2345 rpm   ▸        Automatic · Minimum · RPM steps · Maximum
 Fan 2 — 2610 rpm   ▸
 Sensors            ▸        pick up to 3 for the menu bar · Sensors window…
 Force maximum for 60 s
 Pause control
 Automatic fallback: on
 Show °F · Launch at login
 Quit Fan Menu
```

## Safety

Fan control means trusting a tool with your fans. Fan Menu:

- releases control on quit, on sleep, on unreadable sensors and on refused writes — the failure mode is always "back to firmware", never "stuck in manual";
- detects a competing controller and says so;
- clamps every target to the fan's reported min/max;
- keeps a plain-Swift, ~2,000-line, dependency-free codebase you can read in one sitting.

Quit any other fan-control tool first — its privileged helper wins writes and Fan Menu will warn you that it is being overridden.

## Repository layout

```
Sources/     the app: SMC transport, sensor catalog, control engine, menus
Helper/      the 80 KB setuid write helper
Support/     Info.plist
Tools/       research CLIs used to map the SMC (fan control, key sweep, HID probe)
docs/        full SMC key table dumped from a Mac16,7 (M4 Pro)
```

## License

MIT — see [LICENSE](LICENSE).
