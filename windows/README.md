# Record a window on Windows

## Build from source

Build from the repository root in PowerShell with Visual Studio 2022,
Desktop development with C++ and a Windows SDK. I used SDK 10.0.26100.0.

```powershell
.\windows\build.cmd
.\dist\clot.exe doctor
.\dist\clot.exe demo --out forma.mp4
.\dist\clot.exe record
```

The build embeds the compute shaders in a single x64 executable. Recording
uses Windows Graphics Capture, Direct3D 11 and Media Foundation. It needs
an unlocked desktop, Windows 10 version 2004 or later and a D3D11 GPU.
The available encoders depend on Windows and the installed driver.

Run `clot` in a terminal for help. Double-click `clot.exe` or run
`clot record` to choose one window. Click **Stop clot** or press **Ctrl+C**
to save the MP4. Covering the window is fine. Closing or minimizing it
ends the take. The default is silent
1080p60 H.264. The [recording options](../README.md#record) also apply here.

```powershell
.\dist\clot.exe windows
.\dist\clot.exe record --window notepad --duration 8 --out notes.mp4
.\dist\clot.exe record --blur 0,0,0.25,1 --theme minimal
.\dist\clot.exe record --display --res 4k --codec hevc
```

## Windows behavior

- Select a window by numeric ID, process name or title. If several windows
  match, pass the ID. Only `--display` records the entire primary monitor.
- Human takes poll the mouse over the source. Very short clicks can be missed.
  `--no-pointer` disables the pointer, rings and click zoom.
- Window audio includes the owning process and its children, which can
  include other tabs or windows. If process loopback is unavailable,
  `--audio system` fails. With `--display` it records the default playback
  device. `--mic` uses the default microphone. `--audio both` mixes the two.
  The optional track is stereo 48 kHz AAC.
- The compositor ports [the Metal shader](../src/composite.metal) to HLSL
  and uses [the same camera springs](../src/motion.h). It copies NV12
  frames into Media Foundation buffers. Windows can select a software
  encoder. Check `--json` for the actual take.
- Choose an existing directory on a volume with persistent ACLs, such as
  NTFS. The recorder stages the movie in a private directory, checks the
  compressed frame count and publishes it without replacing existing files.
  If another process claims the name, use the returned `path`.

## MCP

```powershell
.\dist\clot.exe mcp
.\dist\clot.exe mcp --allow-app notepad
```

The Windows executable implements the [six tools](../README.md#give-an-agent-a-camera)
in C++ using Windows.Data.Json. An unscoped server lists no windows.
Use `list_windows` with `{"pick":true}` for one take starting within five
minutes. A fixed `--allow-window` binds an ID to its process. An
`--allow-app` grant covers all windows matching that executable name.
The server accepts a filename inside its local output directory only.
Agent cues affect the movie and send no desktop input.
The server acknowledges a cue after it submits the frame containing it.
If recording stops first, the cue returns an error.

Connect only trusted clients. A client can request microphone audio even
for the built-in demo if Windows permits microphone access for desktop apps.

## Tests

The Windows x64 workflow builds the unsigned executable, runs CLI and MCP
tests against the extracted ZIP and saves the ZIP and its SHA-256 checksum
as an Actions artifact. Run `python windows/package.py` after building to
repeat the packaging and protocol checks locally.

Use Python 3 with Tk and put ffmpeg and ffprobe on PATH for the media
checks. The first command runs the upstream protocol tests with a Windows
pipe reader. The others open disposable windows on an unlocked desktop.
Add `--audio` to the last command to test Stop and window closure at 1 fps.
This plays a quiet tone in the test process and requires WASAPI process loopback.

```powershell
python -B windows\tests\mcp.py --protocol
python -B windows\tests\smoke.py
python -B windows\tests\picker.py
python -B windows\tests\mcp.py
```
