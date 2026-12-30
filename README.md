<p align="center">
  <img src="assets/clot-logo.svg" alt="clot" width="430">
</p>

<p align="center"><strong>Record a Mac window. Follow the clicks. Get an MP4.</strong><br>
A native screen studio for humans and coding agents.</p>

<p align="center">
  <img alt="macOS 15+ Apple Silicon" src="https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-26282d?style=flat-square&amp;labelColor=18191b">
  <img alt="Binary 384.864 KB" src="https://img.shields.io/badge/binary-384.864%20KB-26282d?style=flat-square&amp;labelColor=18191b">
  <img alt="60 FPS VideoToolbox" src="https://img.shields.io/badge/60%20FPS-VideoToolbox-26282d?style=flat-square&amp;labelColor=18191b">
  <img alt="CLI + MCP" src="https://img.shields.io/badge/CLI-%2B%20MCP-26282d?style=flat-square&amp;labelColor=18191b">
  <img alt="Blood + ObjC" src="https://img.shields.io/badge/Blood-%2B%20ObjC-26282d?style=flat-square&amp;labelColor=18191b">
  <a href="LICENSE"><img alt="MIT" src="https://img.shields.io/badge/license-MIT-26282d?style=flat-square&amp;labelColor=18191b"></a>
</p>

> **On Linux?** Build the Wayland backend from source. [Start here](#linux-wayland).

## Quickstart

On Windows x64, [build and run clot from source](windows/README.md).

[clot v0.3.0](https://github.com/isthisben/clot/releases/tag/v0.3.0) adds
[fixed blur regions](#blur-part-of-a-window) that follow click zooms.
[Audio](#record-sound) stays off by default.

On an Apple Silicon Mac running macOS 15 or later, choose one install method.

**Homebrew**

```sh
brew install isthisben/tap/clot
```

Homebrew installs the version pinned in the [tap](https://github.com/isthisben/homebrew-tap).
Use `brew upgrade clot` to update or `brew uninstall clot` to remove it.

**Shell installer**

```sh
curl -fsSL https://raw.githubusercontent.com/isthisben/clot/main/install.sh | sh && export PATH="$HOME/.local/bin:$PATH"
```

The script downloads the latest release, checks the archive checksum and
the executable’s signature, then installs `clot` in `~/.local/bin`. Keep that
directory on your `PATH` for future sessions.

With either method, run `clot --version` to check the installation without
recording permissions. If you have both copies, `type -a clot` shows which
runs first. Homebrew leaves the shell installer’s copy alone.

The v0.3.0 binary is ad hoc signed. If Gatekeeper blocks it, stop and compare
`shasum -a 256 "$(command -v clot)"` with the **`clot`** entry in
[SHA256SUMS for the installed version](https://github.com/isthisben/clot/releases).
Do not run a mismatched binary. A match does not imply Apple notarization.

**Record a window**

```sh
clot doctor
clot record
```

Choose a window and walk through your demo. Each click eases the camera in
and back out. Press **Ctrl-C** or click **Stop clot** in the menu bar to save
the MP4 in the current directory. The clock shows minutes, seconds and frames.
No Electron, FFmpeg or Blood installation is required.

## Linux (Wayland)

A native Linux backend for Ubuntu 24.04 and distributions based on it, with the
same CLI, MCP tools, camera motion and themes as macOS.

```sh
sudo apt install clang lld pkg-config libglib2.0-dev libpipewire-0.3-dev \
  libavcodec-dev libavformat-dev libavutil-dev libegl-dev libgles-dev
sh scripts/build-linux.sh
dist/clot doctor
dist/clot record          # choose a window in your desktop's own dialog, Ctrl-C to finish
dist/clot record --remember  # the same, and let clot reopen this window later
dist/clot record --again     # that window, and no dialog while the permission holds
claude mcp add --transport stdio clot -- "$PWD/dist/clot" mcp
```

| Step | macOS | Linux |
| --- | --- | --- |
| Capture | ScreenCaptureKit | ScreenCast portal and PipeWire, shared GPU buffers when possible |
| Compositor | Metal | OpenGL ES 3 |
| Encoder | VideoToolbox | VA-API or NVENC, x264 on the CPU as a last resort |
| Sound | ScreenCaptureKit | PipeWire: the default output, the default microphone, or both |

Measured on an early build, on Pop!_OS 24.04 with COSMIC, an Intel iGPU and an RTX 4060 laptop, recording
1080p60 H.264 from a generated 1920 × 1200 picture for eight seconds each. 100% is one core.

| Encoder | CPU | Resident memory | Its own share (PSS) |
| --- | ---: | ---: | ---: |
| VA-API (Intel) | 12.7% | 164 MiB | 75 MiB |
| NVENC (NVIDIA) | 19.2% | 312 MiB | 214 MiB |

Tested on COSMIC and GNOME 46 with Intel graphics, and in CI on Ubuntu 24.04 with GNOME
on a machine without a GPU. KDE offers the same portal, but nobody has tried it yet.

**What differs**

- Wayland does not let apps list windows or pick one by name. `clot windows`,
  `--window NAME`, `--allow-app` and `--allow-window` therefore do not work.
  The desktop's sharing dialog replaces them.
- A choice lasts for one take. Only `--remember` asks the desktop to keep the permission,
  for `--again` to use. Both also work with `clot mcp`.
- System sound is everything on the default output, not one app.
- Wayland never tells one app about clicks in another. A person's take zooms where the
  pointer comes to rest, without a click ring, unless your account can already read mouse
  devices. Agents send `click_cue` instead.
- The built-in demo app is macOS only, so `record_demo` needs a `window_id`.
- The binary links to the system's FFmpeg 6 libraries, so build on the release you use.

`python3 tests/linux.py` records a generated picture through the MCP server with
each encoder and checks the files. It needs GStreamer, `pw-dump` and `ffprobe`.
`dbus-run-session -- /usr/bin/python3 tests/contract.py` checks file modes, overlapping and
cancelled requests, sound and what clot asks the desktop for, without touching your session.

## Launch film

<!-- For inline playback, replace the poster line with a GitHub user-attachments URL on its own line. -->

[![Watch the clot launch film. A red kinetic sculpture in Forma, recorded with clot.](assets/forma.png)][film]

[▶ Watch with sound][film] · 32 seconds · 1080p60

[film]: https://github.com/isthisben/clot/releases/download/v0.1.0/clot-launch.mp4

*Frame 220 of an unedited ten-second demo. [Capture details](benchmarks/demo.json).
Run `clot demo --out forma.mp4` to record your own copy.*

## Record

```sh
clot doctor
clot windows
clot record --window "Safari" --duration 12 --out walkthrough.mp4
clot record --window 612 --theme minimal --fps 30
clot record --display --res 4k --codec hevc --theme macos
clot demo --out forma.mp4
```

The last command opens a small kinetic design tool, changes the geometry and
ink, and expands the preview. It records that real AppKit window for ten seconds
through the same capture pipeline. The scripted clicks stay inside the demo.

| Option | Behavior |
| --- | --- |
| `--window NAME_OR_ID` | Select a window ID, app, bundle ID or title. Ambiguous names require an ID. |
| `--display` | Record the entire main display, including other visible apps. Only the CLI offers this. |
| `--fps 60` | Output rate from 1 to 60. Defaults to 60. |
| `--res 1080p` | 1920 × 1080 by default. `4k` selects 3840 × 2160. |
| `--theme blood` | Crimson gradient, `minimal` solid gray, or `macos` violet and peach. |
| `--codec h264` | Hardware H.264 by default. `hevc` requires hardware HEVC. |
| `--audio MODE` | `none` (default), `system`, `mic` or `both`. A bare `--audio` means `system`. |
| `--blur x,y,w,h` | Blur a fixed part of the window. Repeat for up to eight regions. |
| `--mic` | Shorthand for `--audio=mic`. |
| `--duration 7.5` | Stop after the nearest whole frame. Omit for an open-ended human take. |
| `--out PATH` | New `.mp4` in an existing folder. Existing files are never replaced. |
| `--no-pointer` | Hide the pointer and turn off click zooms and rings. |
| `--json` | Print machine-readable results, including source rate, encoder rate, bytes and timings. |
| `--dry-run` | Validate the command and print the resolved options as JSON, recording nothing. |

A typo'd flag suggests the intended one: `clot record --fsp 30` fails with
`unexpected '--fsp' for record; did you mean '--fps'?`.

Value options accept both `--fps 30` and `--fps=30` (likewise `--window=`,
`--out=`, `--blur=` and the rest). The equals form also lets a value itself
start with dashes, as in `--window=--help`. Switches such as `--display`
take no value and reject `--display=true`.

### Blur part of a window

Blur the left quarter of the window, or cover two separate areas in the demo.

```sh
clot record --window "Safari" --blur 0,0,0.25,1 --out walkthrough.mp4
clot demo --blur 0.10,0,0.12,0.09 --blur 0.70,0.12,0.27,0.10 --out preview.mp4
```

Use fractions of the entire source, including the title bar. `x,y` mark the
top-left corner and `w,h` give the width and height. All four values are in
`0..1`. Both dimensions must be positive, and the rectangle must fit inside
the source. With `--display`, use the whole main display as the source.

Metal blurs the source before the camera zooms or pans. The blur stays on
the same window area, so text that scrolls out of it becomes visible.
The cursor and click rings are drawn on top. Check the recording before
sharing it. For secrets, hide the content at the source. Blur can leave
large shapes and text recognizable.

### Record sound

```sh
clot record --window "Safari" --audio=system --out app.mp4
clot demo --mic --out narration.mp4
clot record --window 612 --audio both --out walkthrough.mp4
```

Omit audio for a video-only MP4, or pass `--audio=none` explicitly. Sound
adds one stereo 48 kHz AAC track. `system` follows the ScreenCaptureKit
filter. A window can include audio from other windows of its app. Use
`--display` only if you intend to capture the whole main display and system
sound. A quiet app, including the built-in demo, can produce silent AAC.

`mic` uses the default input. `both` mixes system and microphone sound with
headroom. Use headphones to keep speaker sound out of the microphone.
The JSON result includes `audio` and per-source `audio_frames` for audio
takes. These count 48 kHz frames received, including digital silence.
Check `warning` for missing samples or an interrupted take.

**Permissions.** Run `clot doctor` from the process that will launch clot.
For other apps, allow that host under System Settings → Privacy & Security →
Screen & System Audio Recording, then relaunch it. The Mac must be unlocked.
Microphone permission is optional. The first CLI mic take can prompt for it.
If denied, enable the launching host under Privacy & Security → Microphone.
`clot doctor --json` reports `microphone` as `authorized`, `denied`, `restricted`
or `not_determined` without prompting or changing the readiness exit code.
Input Monitoring enables a listen-only click observer. Without it, clot polls
the left-button counter. Accessibility is reported for diagnosis and is
optional. The recorder never asks for keyboard input or changes privacy settings.

**Scope.** A human take samples the system pointer only over the chosen window
or display. An overlapping window hides the pointer from the recording. The
stream excludes the system cursor, so a second pointer cannot appear behind
the smoothed one. A closed or unavailable source ends capture and returns a
warning with the playable portion when possible. Recordings stay local and default to silent video. There is no upload step or background service.

**Saving.** If another process claims the filename mid-take, clot keeps
both files. Use the recovery path printed at the end. MCP and JSON results
return the actual `path` alongside `recovered: true` and `requested_path`.
If the destination becomes read-only, the verified movie can remain in its
private staging folder. Paste the reported path into Finder’s **Go to Folder**
dialog to open it.

## Interface

A native Blood GUI for recording: choose **Window** (from a refreshable window list
that shows each window's size, preselecting it when only one exists),
**Display** or **Demo**, set frame rate, resolution, theme, codec, audio, a fixed
**blur region** preset (left or right sidebar, top bar or bottom bar), whether the
pointer shows, where takes save (**Movies**, **Desktop** or **Home**) and a
**max duration** (1, 5 or 10 minutes), then **Record** or **Stop**. An estimate
of megabytes per minute at the chosen settings is shown before you start, and
every option is remembered between launches in `~/.clot-ui-settings.json`.
**Check permissions** runs `clot doctor --json` and summarizes it in the window.
While recording, the status line shows a red `● REC` timer; if finishing a take
stalls, the UI escalates from interrupt to terminate after about fifteen
seconds instead of waiting forever. The saved path, duration, size, recent
takes and any warning or error appear in the window, with **Open folder** to
reveal the last take.

```sh
make interface
dist/clot-ui            # sibling dist/clot, or `clot` on PATH; or: dist/clot-ui /path/to/clot
make dmg                # dist/Clot Recorder.dmg: drag Clot Recorder.app to Applications
```

The UI builds as a separate `dist/clot-ui` binary with the pinned Blood compiler, so
`clot` keeps its small release footprint. Takes save to `~/Movies`
(falling back to `~/Desktop`, then your home folder). Launch it from a terminal with
Screen Recording permission for the host (`clot doctor`), or install `Clot Recorder.app` from
the DMG and allow it under Privacy & Security. `make check-interface` and
`make test-interface` check and test the UI.

## Give an agent a camera

Register clot with [Codex](https://developers.openai.com/codex/mcp/).

```sh
codex mcp add clot -- clot mcp
```

For [Claude Code](https://code.claude.com/docs/en/mcp), register the same stdio server.

```sh
claude mcp add --transport stdio clot -- clot mcp
```

For [Cursor](https://cursor.com/docs/context/mcp), put this entry in
`.cursor/mcp.json`. Use the absolute binary path if the editor cannot see your shell's `PATH`.

```json
{
  "mcpServers": {
    "clot": { "command": "clot", "args": ["mcp"] }
  }
}
```

Try asking your agent to **call `record_demo` and return the local MP4 path**.
With no arguments this runs the built-in demo on macOS. To record your own UI, use
`list_windows` with `{"pick":true}` and choose one window locally. That choice
allows one take started within five minutes. An unscoped server never returns
a full desktop inventory.

For repeatable runs, limit the server at launch. An ID is bound to the owning
process. An app name or bundle ID permits all matching windows for the session.

```sh
clot mcp --allow-window 612 --output-dir "$HOME/Movies"
clot mcp --allow-app com.example.MyApp
```

| MCP tool | Example arguments | Result |
| --- | --- | --- |
| `list_windows` | `{"pick":true}` | Locally approved IDs, apps, titles and point dimensions |
| `start_recording` | `{"window_id":612,"out":"feature.mp4"}` | A recording ID once the first real frame is submitted |
| `move_cursor` | `{"x":0.65,"y":0.40}` | Moves the pointer in the movie only |
| `click_cue` | `{"x":0.65,"y":0.40}` | Adds a click ring and focuses the camera |
| `stop_recording` | `{}` | Drains, verifies and saves the take. Safe to retry. |
| `record_demo` | `{"window_id":612,"duration":8}` | Timed take of an approved window, or on macOS the built-in demo if the ID is omitted |

The agent's UI driver performs the actual actions. External MCP recordings
start with no pointer. Send a cue only for an action in the selected window.
Coordinates run from `(0,0)` at its top left to `(1,1)` at its bottom right.
Include browser chrome in the window bounds. A viewport-only point needs
the viewport offset before normalization.

Both `start_recording` and `record_demo` accept an optional `blur` array
with up to eight rectangles in the same coordinates as `move_cursor` and
`click_cue`. For example, to blur a sidebar during a timed take, pass

```json
{"window_id":612,"duration":8,"blur":[{"x":0.0,"y":0.0,"w":0.25,"h":1.0}]}
```

Both tools also accept `fps`, `res`, `theme`, `codec`, `duration`, `out` and
optional `audio` (`none`, `system`, `mic`, `both`). For example, call
`start_recording` with `{"window_id":612,"audio":"both"}` or `record_demo`
with `{"duration":4,"audio":"mic"}`. Omitting `audio` keeps the take silent.

**Microphone access applies to the host.** Once macOS grants it, an agent
connected to `clot mcp` can request `mic` or `both` directly, including for
the built-in demo without a window grant. Connect only trusted clients.
MCP returns an error if permission is missing. To grant it, start a CLI mic
take from the same host. The menu bar shows `+ mic` during microphone takes.

MCP output is confined to a filename in the server's chosen directory. The
default timeout is 120 seconds for start/stop and 10 seconds for one-shot
takes. The limit is 600 seconds. Use start/stop when a take could exceed
your client's tool timeout. Cancellation or disconnect finalizes the frames
already recorded. One session owns one recording at a time.

## Inside the binary

```mermaid
flowchart LR
  CLI[Human CLI] --> Blood[Blood]
  MCP[Agent over stdio] --> Blood
  Blood --> Native[Objective-C session]
  Native --> SCK[ScreenCaptureKit]
  SCK --> GPU[Metal compositor]
  Input[Mouse or explicit cues] --> Spring[Camera spring]
  Spring --> GPU
  GPU --> VT[VideoToolbox]
  VT --> Writer[AVAssetWriter]
  SCK --> Audio[Optional system and microphone PCM]
  Audio --> Mix[48 kHz stereo mix]
  Mix --> Writer
  Writer --> MP4[Verified local MP4]
```

ScreenCaptureKit delivers images when the source changes. The compositor
advances on a separate presentation clock, so the camera stays smooth over
a motionless app. Hardware encoding is required and checked at runtime.
The writer checks every compressed sample's timestamp before an exclusive
rename makes the finished file visible. Audio uses the same monotonic start
as video. The mixer trims pre-roll, resamples native mic input, fills gaps
with silence and drains to the last video frame before the file is closed.

## Benchmarks

<!-- usage:start -->
The v0.3.0 arm64 executable is **384,864 bytes** after stripping and ad hoc
signing (+16,592 bytes versus v0.2.0). On an Apple M5 Pro running macOS 26.5.2,
three six-second 1080p60 H.264 captures per mode gave these results with blur off.

| Recorder | Median CPU | Peak CPU | Median RSS | Peak RSS |
| --- | ---: | ---: | ---: | ---: |
| Video only | 13.85% | 26.11% | 56.06 MiB | 56.75 MiB |
| System audio | 17.70% | 25.86% | 61.10 MiB | 61.86 MiB |

100% CPU means one logical core. Medians are the median of three run
medians. Peaks are the highest individual samples across the three runs.
CPU is averaged over each roughly 125 ms interval.
<!-- usage:end -->

[Method, raw data and repeat measurements](BENCHMARKS.md) · [Launch film source](video/)

## Build and test

Build on Apple Silicon with Xcode 26, Python 3.9+ and Blood 0.0.19.
The bootstrap target checks the compiler archive against its pinned SHA-256
and installs it under `.tools/` in this checkout. An existing pinned compiler
on `PATH` or supplied through `BLOOD` also works.

```sh
make bootstrap
make release
make test
make test-media
make test-live
make test-audio
make benchmark-cpu
make benchmark
```

`make test` runs Blood tests, native motion checks, malformed stdio requests
and an offline installer test. The media suite uses generated surfaces
to check both blur directions and compare every pixel outside the regions
through a zoom, pan and reset. The live suite checks masked and sharp text
in decoded recordings of test-owned windows. It needs an unlocked session
with Screen Recording access. `make test-audio` also plays a quiet stereo
test signal from a test window. `make test-mic` includes those checks and
two short microphone takes, which it discards after decoding. The paired
CPU and RSS benchmark (`make benchmark-cpu`, also available as
`make benchmark-audio`) uses a quiet app and never opens the mic.
With both clients installed, `make test-clients`
also checks Codex registration and a Claude Code connection in disposable
profiles. `make test-soundtrack` checks a replacement audio track in a
five-second trailer render. Use [the film instructions](video/README.md)
to render and verify the full launch film.

`scripts/build-release.sh` produces `dist/clot`, `dist/clot-macos-arm64.tar.gz`
plus the installer’s `.sha256` file and `dist/SHA256SUMS`. The ad hoc
signed build targets macOS 15.0. Developer ID signing, notarization and Gatekeeper behavior on
a clean Mac are separate distribution checks.

For tags with the Windows port, publishing a GitHub release or prerelease
runs the [Windows release workflow](.github/workflows/windows-release.yml).
It tests the unsigned x64 build and attaches `clot-windows-x64.zip` and
`clot-windows-x64.zip.sha256` to that release. The tag must match
`clot --version` (`vX.Y.Z` or `X.Y.Z`) and the release must allow new assets.
Releases created by another workflow with its default
[`GITHUB_TOKEN`](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow)
do not trigger this workflow.

## License

[MIT](LICENSE). See [third-party notices](licenses/) for the Blood runtime,
Unicode data and native-kit protocol lineage.
