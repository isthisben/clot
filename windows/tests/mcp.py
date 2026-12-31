"""Check MCP authorization and stdio against a local, test-owned Tk window."""
import argparse
from array import array
import json
import multiprocessing as mp
from pathlib import Path
import queue
import runpy
import subprocess
import sys
import tempfile
import threading
import time

from smoke import fixture

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
import common


class Client(common.Client):
    """select.select only works on sockets on Windows, so read stdio on a thread."""

    def __init__(self, *args):
        super().__init__(*args)
        self.responses = queue.Queue()

        def pump():
            for line in self.p.stdout:
                self.responses.put(line)
            self.responses.put(None)

        threading.Thread(target=pump, daemon=True).start()

    def read(self, timeout=15):
        line = self.responses.get(timeout=timeout)
        assert line, "MCP disconnected"
        response = json.loads(line)
        assert response["jsonrpc"] == "2.0"
        return response

    def close(self):
        super().close()
        assert self.responses.get(timeout=2) is None, "unexpected response at shutdown"


def tone_fixture(ready, stop):
    """Keep playing in the selected process throughout the writer's drain."""
    import winsound

    with tempfile.TemporaryDirectory() as folder:
        tone = Path(folder) / "tone.wav"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                        "sine=frequency=997:sample_rate=48000:duration=1", "-af", "volume=0.03", tone],
                       check=True)
        winsound.PlaySound(str(tone), winsound.SND_FILENAME | winsound.SND_ASYNC | winsound.SND_LOOP)
        try:
            fixture(ready, stop)
            # Keep the process audible after the test window has closed.
            ready.send(time.perf_counter())
            time.sleep(.5)
        finally:
            winsound.PlaySound(None, 0)


def check_audio(take):
    assert take["frames"] == 1, take
    cutoff = int(take["record_s"] * 48000)
    assert 0 < take["audio_frames"]["system"] <= cutoff, take
    pcm = array("h", subprocess.check_output(["ffmpeg", "-v", "error", "-i", take["path"],
                "-map", "0:a:0", "-ac", "1", "-ar", "48000", "-f", "s16le", "-"]))
    # Leave room for AAC priming and overlap around the cut.
    assert max(map(abs, pcm[:cutoff])) > 10, "missing test tone"
    assert cutoff + 4096 < 48000 <= len(pcm), take
    assert max(map(abs, pcm[cutoff + 4096:])) <= 1, "missing silent tail"
    print(f"Verified 1 fps audio stop at {cutoff} samples and silence through the end of the frame.")


def check(binary, folder, hwnd, close_window):
    common.BIN = binary
    options = ["--output-dir", folder]
    with Client(*options) as c:
        for line, code in [(b"{", -32700), (b"\xff", -32700), (b"1e999999", -32700),
                           (b"a" * 65537, -32700), (b'{"jsonrpc":"2.0","method":false}', -32600)]:
            c.p.stdin.write(line + b"\n")
            assert c.read()["error"]["code"] == code
        assert c.rpc("ping")["result"] == {}
        assert {tool["name"] for tool in c.rpc("tools/list")["result"]["tools"]} == {
            "list_windows", "start_recording", "stop_recording", "move_cursor", "click_cue", "record_demo"}
        assert c.call("list_windows")["windows"] == []
        c.call("record_demo", {"window_id": hwnd, "duration": .25}, fail=True)
        c.call("start_recording", {"display": True}, fail=True)
        for name in ["../escape.mp4", r"..\escape.mp4", r"C:\file.mp4", "x:stream.mp4",
                     "CON.mp4", "nUL .mp4", "COM1.mp4", "file\0name.mp4"]:
            c.call("record_demo", {"out": name, "duration": .25}, fail=True)
        assert not list(folder.iterdir())

    with Client(*options, "--allow-window", str(hwnd)) as c:
        windows = c.call("list_windows")["windows"]
        assert [w["window_id"] for w in windows] == [hwnd]
        app = windows[0]["app"]
        c.call("list_windows", {"pick": True}, fail=True)
        c.call("start_recording", {"window_id": hwnd, "fps": 1.5}, fail=True)
        start = c.call("start_recording", {"window_id": hwnd, "out": "window.mp4"})
        assert start["window_id"] == hwnd
        assert not Path(start["path"]).exists()
        assert c.call("move_cursor", {"x": .1, "y": .2})["clicks"] == 0
        assert c.call("click_cue", {"x": .4, "y": .6})["clicks"] == 1
        time.sleep(.35)
        take = c.call("stop_recording")
        assert take == c.call("stop_recording")
        assert take["recording_id"] == start["recording_id"]
        assert take["clicks"] == 1 and take["pointer_frames"] > 0
        assert Path(take["path"]).stat().st_size == take["bytes"] > 0

        # start_recording returns after frame 1. At 1 fps the writer is still
        # open, but a one-second take has no second frame to carry a cue.
        c.call("start_recording", {"window_id": hwnd, "duration": 1, "fps": 1})
        for cue in ("click_cue", "move_cursor"):
            c.call(cue, {"x": .25, "y": .75}, fail=True)
        last = c.call("stop_recording")
        assert last["frames"] == 1 and last["clicks"] == last["pointer_frames"] == 0

        # Stop as soon as the click is acknowledged, with no extra sleep.
        slow = {"window_id": hwnd, "duration": 2, "fps": 1}
        c.call("start_recording", slow)
        click = c.call("click_cue", {"x": .25, "y": .75})
        take = c.call("stop_recording")
        assert click["clicks"] == take["clicks"] == 1, (click, take)
        assert take["frames"] == 2 and take["pointer_frames"] == 1, take

        # A pipelined stop must still be served while the next frame is due.
        c.call("start_recording", slow)
        cues = [c.request("tools/call", {"name": name, "arguments": {"x": .2, "y": .4}})
                for name in ("move_cursor", "click_cue")]
        stop_id = c.request("tools/call", {"name": "stop_recording"})
        replies = {r["id"]: r for r in (c.read(), c.read(), c.read())}
        for cue_id in cues:
            c.unpack(replies[cue_id], fail=True)
        take = c.unpack(replies[stop_id])
        assert take["frames"] == 1 and take["clicks"] == take["pointer_frames"] == 0, take

        if close_window:
            c.call("start_recording", {"window_id": hwnd, "fps": 1, "audio": "system"})
            time.sleep(.3)
            check_audio(c.call("stop_recording"))

        key = c.request("tools/call", {"name": "record_demo",
                        "arguments": {"window_id": hwnd, "duration": 2, "fps": 24}})
        c.call("record_demo", {"window_id": hwnd, "duration": .25}, fail=True)
        assert c.rpc("ping")["result"] == {}
        result = c.read()
        assert result["id"] == key
        timed = c.unpack(result)
        assert timed["frames"] == 48 and timed["pointer_frames"] == 0
        assert Path(timed["path"]).parent.samefile(folder)

        key = c.request("tools/call", {"name": "record_demo",
                        "arguments": {"window_id": hwnd, "duration": 30}})
        c.rpc("ping")
        time.sleep(.3)
        c.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": key}})
        assert c.call("stop_recording")["duration_s"] < 5
        c.call("start_recording", {"window_id": hwnd, "out": "disconnect.mp4"})
        time.sleep(.3)
    assert (folder / "disconnect.mp4").stat().st_size > 0

    with Client(*options, "--allow-app", app) as c:
        windows = c.call("list_windows")["windows"]
        assert all(w["app"].lower() == app.lower() for w in windows)
        assert any(w["window_id"] == hwnd for w in windows)
        collision = folder / "claimed.mp4"
        c.call("start_recording", {"window_id": hwnd, "out": collision.name})
        collision.write_bytes(b"untouched")
        time.sleep(.3)
        take = c.call("stop_recording")
        assert take["recovered"] and collision.read_bytes() == b"untouched"
        assert Path(take["requested_path"]).samefile(collision)
        recovered = Path(take["path"])
        assert recovered.parent.samefile(folder) and recovered.stat().st_size == take["bytes"] > 0

        if close_window:
            # record_demo finishes on its own when the selected source disappears.
            started = time.perf_counter()
            key = c.request("tools/call", {"name": "record_demo", "arguments": {
                "window_id": hwnd, "duration": 2, "fps": 1, "audio": "system"}})
            c.rpc("ping")
            time.sleep(.11)
            closed = close_window()
            reply = c.read()
            assert reply["id"] == key
            take = c.unpack(reply)
            # wall_s includes startup. Allow for delivery of the close event.
            assert take["wall_s"] - take["finalize_s"] <= closed - started + .04, take
            check_audio(take)
    print("Verified MCP scopes, filename checks, cues, 1 fps cutoff, retry, timed take, cancellation, EOF and recovery.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bin", type=Path, default=ROOT / "dist/clot.exe")
    parser.add_argument("--protocol", action="store_true",
                        help="Run the upstream CLI and MCP protocol suite without opening windows")
    parser.add_argument("--audio", action="store_true", help="Also test early stop with a quiet tone")
    args = parser.parse_args()
    if args.protocol:
        common.BIN = args.bin.resolve()
        common.Client = Client
        with tempfile.TemporaryDirectory(prefix="clot protocol ") as folder:
            common.BUILD = Path(folder)
            version = common.run(common.BIN, "--version").stdout
            assert common.run(common.BIN, "-V").stdout == version
            help_text = common.run(common.BIN, "--help").stdout
            for flags in [[], ["help"], ["record", "--help"], ["mcp", "-h"], ["-V", "--help"]]:
                assert common.run(common.BIN, *flags, timeout=5).stdout == help_text
            occupied = Path(folder) / "existing.mp4"
            occupied.touch()
            for flags in [["demo", "--no-pointer"], ["record", "--blur", ".5,0,1e-10,1"]]:
                result = common.run(common.BIN, *flags, "--out", occupied, check=False, timeout=5)
                assert result.returncode == 2, result
            print("Verified CLI version, help, option scope and blur precision.")
            runpy.run_path(str(ROOT / "tests/protocol.py"))
        sys.exit()
    reader, writer = mp.Pipe(duplex=False)
    stop = mp.Event()
    proc = mp.Process(target=tone_fixture if args.audio else fixture, args=(writer, stop))
    proc.start()
    try:
        assert reader.poll(10), "test window did not open"
        hwnd = reader.recv()
        assert hwnd and proc.is_alive()

        def close_window():
            stop.set()
            assert reader.poll(3), "test window did not close"
            return reader.recv()

        with tempfile.TemporaryDirectory(prefix="clot MCP ") as folder:
            check(args.bin.resolve(), Path(folder), hwnd, close_window if args.audio else None)
    finally:
        stop.set()
        proc.join(3)
        if proc.is_alive():
            proc.terminate()
            proc.join()
