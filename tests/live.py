"""End-to-end tests on an unlocked Mac. Only test-owned windows are recorded."""
import json
from pathlib import Path
import select
import signal
import subprocess as sp
import tempfile
import time
from common import BIN, BUILD, Client, Fixture, checked_take, cli, evidence, inspect, play
from quality import opening

root = Path(tempfile.mkdtemp(prefix="live-", dir=BUILD))
doctor = cli("doctor", check=False)
assert doctor["unlocked"] and doctor["screen_recording"] and doctor["hardware_h264"], doctor
checks = {}


def keeps_display_awake(pid):
    assertions = sp.check_output(["pmset", "-g", "assertions"], timeout=5).splitlines()
    return any(f"pid {pid}(".encode() in line and b"PreventUserIdleDisplaySleep" in line
               for line in assertions)


def verify(label, data, frames=None, playback=False, motion=False, masked=None):
    folder = root / Path(data["path"]).stem if motion or masked is not None else None
    info = checked_take(data, expected=frames, playback=playback, folder=folder, label_edges=masked is not None)
    if masked is not None:
        # First decoded frame, before click zoom. Always keep the center label sharp.
        edges = info["label_edges"]
        assert set(edges) == {"Forma", "Geometry", "Kinetic study"}
        for name, peak in edges.items():
            assert (0 < peak < 50 if name in masked else peak > 150), (label, edges)
    if motion:
        info["opening"] = opening(json.loads((folder/"decode.json").read_text()))
    private = {"path", "requested_path", "window_id", "recording_id"}
    checks[label] = dict(take={k: v for k, v in data.items() if k not in private},
                         decode=info)
    print(f"ok • {label} • {data['frames']} frames, {data['clicks']} clicks", flush=True)


# Keep the panel edge and center artwork visible for the motion checks.
blur = [dict(x=.10, y=0, w=.12, h=.09), dict(x=.70, y=.12, w=.27, h=.10)]
both = {"Forma", "Geometry"}
demo = cli("demo", "--blur", ".10,0,.12,.09", "--duration", "1.8",
           "--blur", ".70,.12,.27,.10", "--out", root / "cli-demo.mp4")
assert demo["clicks"] == 1 and demo["input"] == "demo"
verify("CLI built-in window with two blur regions", demo, 108, True, motion=True, masked=both)

# Larger than any CGWindowID, including when the last digit is removed.
digits = "4294967296123"
with Fixture("--title", digits) as numbered:
    take = cli("record", "--window", digits, "--duration", "0.4", "--out", root / "digits.mp4")
    assert take["window_id"] == numbered.wid
    verify("CLI exact numeric title", take, 24)
    miss = cli("record", "--window", digits[:-1], "--duration", "0.4", "--out", root / "miss.mp4", check=False)
    assert "No matching" in miss["error"]
    with Fixture("--title", digits):
        tie = cli("record", "--window", digits, "--duration", "0.4", "--out", root / "tie.mp4", check=False)
        assert "Several windows" in tie["error"]

with Fixture() as window:
    # Filter inside this process. No personal inventory is printed or retained.
    for _ in range(12):
        rows = [r for r in cli("windows")["windows"] if r["window_id"] == window.wid]
        if len(rows) == 1 and (rows[0]["width"], rows[0]["height"]) == (1120, 670):
            break
        time.sleep(.05)
    else:
        raise AssertionError(f"Fixture never reached its content size: {rows}")
    title = f"clot test {window.p.pid}"
    assert rows[0]["title"] == title, "fixture title missing"
    by_name = cli("record", "--window", title, "--duration", "0.75", "--theme", "minimal",
                  "--fps", "24", "--blur", "0,0,.25,1", "--no-pointer", "--out", root / "by-title.mp4")
    assert by_name["window_id"] == window.wid and by_name["pointer_frames"] == 0
    verify("CLI exact title, static source", by_name, 18, masked={"Forma"})
    with Fixture("--title", str(window.wid)):
        by_id = cli("record", "--window", window.wid, "--duration", "1", "--theme", "macos",
                    "--res", "4k", "--codec", "hevc", "--out", root / "4k.mp4")
    assert by_id["window_id"] == window.wid and by_id["width"] == 3840
    assert by_id["input"] in ("event_tap", "mouse_counter")
    verify("CLI ID, live mouse observer, 4K HEVC", by_id, 60, True)

    def interrupt_take(sig, label, target):
        proc = sp.Popen([BIN, "record", "--window", str(window.wid), "--out", target], stdout=sp.PIPE, stderr=sp.PIPE)
        try:
            assert select.select([proc.stderr], [], [], 10)[0]
            ready = proc.stderr.readline()
            assert b"Ctrl-C" in ready, ready
            time.sleep(1.05)
            proc.send_signal(sig)
            if sig == signal.SIGHUP and signal.getsignal(sig) == signal.SIG_IGN:
                # Under nohup the child inherits SIG_IGN. It should keep recording.
                time.sleep(.5)
                assert proc.poll() is None
                proc.send_signal(signal.SIGTERM)
                label = "ignored SIGHUP then SIGTERM"
            out, err = proc.communicate(timeout=10)
            assert proc.returncode == 0 and b"encode fps" in out and str(target).encode() in out, (out, err)
            checks[label] = dict(decode=inspect(target), playback=play(target))
            assert checks[label]["decode"]["decoded"] >= 50
            print(f"ok • {label} finalization and human summary", flush=True)
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=10)

    interrupt_take(signal.SIGINT, "Ctrl-C", root / "interrupt.mp4")
    interrupt_take(signal.SIGHUP, "SIGHUP", root / "hangup.mp4")

    with Client("--output-dir", root, "--allow-window", str(window.wid)) as c:
        approved = c.call("list_windows")["windows"]
        assert len(approved) == 1 and approved[0]["window_id"] == window.wid
        c.call("start_recording", {"window_id": 4294967295}, fail=True)
        args = dict(window_id=window.wid, blur=blur, out="external.mp4")
        assert not keeps_display_awake(c.p.pid)
        start = c.call("start_recording", args)
        assert keeps_display_awake(c.p.pid)
        assert start["window_id"] == window.wid and not Path(start["path"]).exists()
        c.call("start_recording", {"demo": True}, fail=True)
        c.call("list_windows", {"pick": True}, fail=True)
        for v in [-0.01, 1.01, None, False, "0.5"]:
            c.call("move_cursor", dict(x=v, y=0.5), fail=True)
        c.call("click_cue", dict(x=0.4, y=0.5, click=True), fail=True)
        begin = time.monotonic()
        for i in range(150):
            time.sleep(max(0, begin+i/60-time.monotonic()))
            pos = window.at(i/60)
            click = pos.pop("click")
            c.call("click_cue" if click else "move_cursor", pos)
            if i == 48:
                window.p.stdin.write(b"move\n")
                assert select.select([window.p.stdout], [], [], 2)[0]
                assert window.p.stdout.readline() == b"{}\n"
        data = c.call("stop_recording")
        assert not keeps_display_awake(c.p.pid)
        assert data["recording_id"] == start["recording_id"] and data["clicks"] == 1
        assert data["input"] == "cues" and data["pointer_frames"] > 85 and "trace" not in data
        assert c.call("stop_recording") == data
        verify("MCP start, move, click, window move, stop and retry", data, playback=True, motion=True, masked=both)
        uncued = c.call("record_demo", dict(window_id=window.wid, blur=blur, duration=.65, out="hidden.mp4"))
        assert uncued["clicks"] == uncued["pointer_frames"] == 0
        verify("MCP un-cued external window", uncued, 39, masked=both)
        c.call("start_recording", dict(window_id=window.wid, duration=.5, out="auto.mp4"))
        # A partial next line must not freeze the capture clock or deadline.
        c.p.stdin.write(b'{"jsonrpc":"2.0","id":123,')
        time.sleep(.8)
        c.p.stdin.write(b'"method":"ping"}\n')
        assert c.read()["id"] == 123
        verify("MCP partial-line timeout", c.call("stop_recording"), 30)
        # A writer can claim an absent path while we are still recording.
        claimed = root / "claimed.mp4"
        c.call("start_recording", dict(window_id=window.wid, out=claimed.name))
        claimed.write_bytes(b"other writer")
        time.sleep(.35)
        saved = c.call("stop_recording")
        alternate = Path(saved["path"])
        assert saved["recovered"] is True and Path(saved["requested_path"]) == claimed
        assert alternate.parent == root and alternate.name.startswith("clot-recovered-")
        assert claimed.read_bytes() == b"other writer" and c.call("stop_recording") == saved
        verify("MCP late filename collision preserves both files", saved)
        deferred = c.request("tools/call", dict(name="record_demo", arguments=dict(duration=1.6, out="deferred.mp4")))
        assert c.rpc("ping")["result"] == {}
        message = c.read()
        assert message["id"] == deferred
        data = c.unpack(message)
        assert data["clicks"] == 1
        verify("MCP one-shot and concurrent ping", data, 96, True, masked=set())
        job = "ab"
        c.p.stdin.write(br'{"jsonrpc":"2.0","id":"a\u0062","method":"tools/call","params":{"name":"record_demo","arguments":{"duration":30,"out":"cancel.mp4"}}}'+b"\n")
        c.rpc("ping")
        time.sleep(.38)
        c.send(dict(jsonrpc="2.0", method="notifications/cancelled", params=dict(requestId=job)))
        assert c.rpc("ping")["result"] == {}
        partial = c.call("stop_recording")
        assert partial["duration_s"] < 3
        verify("MCP cancellation finalizes a short take", partial)
        c.call("start_recording", dict(window_id=window.wid, out="disconnect.mp4"))
        time.sleep(.35)
    checks["EOF cleanup"] = inspect(root / "disconnect.mp4")
    print("ok • MCP client disconnect", flush=True)

    # Closing the agent's terminal can signal the server before it closes stdin.
    if signal.getsignal(signal.SIGHUP) != signal.SIG_IGN:
        with Client("--output-dir", root, "--allow-window", str(window.wid)) as c:
            c.call("start_recording", dict(window_id=window.wid, out="mcp-hangup.mp4"))
            time.sleep(.5)
            c.p.send_signal(signal.SIGHUP)
            assert c.p.wait(timeout=10) == 0
        checks["MCP SIGHUP"] = inspect(root / "mcp-hangup.mp4")
        print("ok • MCP SIGHUP finalization", flush=True)

    with Client("--output-dir", root, "--allow-app", rows[0]["app"]) as c:
        approved = c.call("list_windows")["windows"]
        assert any(w["window_id"] == window.wid for w in approved)
        assert all(w["app"] == rows[0]["app"] for w in approved)
        c.call("list_windows", {"pick": True}, fail=True)
        data = c.call("record_demo", dict(window_id=window.wid, duration=.4, out="by-app.mp4"))
        assert data["pointer_frames"] == data["clicks"] == 0
        verify("MCP locally scoped app", data, 24)

    # Simulate a destination that loses write access after the private movie
    # has been opened. Neither the requested nor the alternate name can win.
    restricted = root / "restricted"
    restricted.mkdir(mode=0o700)
    with Client("--output-dir", restricted, "--allow-window", str(window.wid)) as c:
        c.call("start_recording", dict(window_id=window.wid, out="blocked.mp4"))
        time.sleep(.35)
        try:
            restricted.chmod(0o500)
            saved = c.call("stop_recording")
        finally:
            restricted.chmod(0o700)
        assert c.call("stop_recording") == saved
    path = Path(saved["path"])
    assert saved["recovered"] is True and Path(saved["requested_path"]) == restricted / "blocked.mp4"
    assert path.parent.parent == restricted and path.parent.name.startswith(".clot.")
    assert path.parent.stat().st_mode & 0o777 == 0o700 and not list(restricted.glob("*.mp4"))
    verify("MCP unwritable destination keeps a private playable take", saved, playback=True)

with Client("--output-dir", root) as c:
    with Fixture() as other:
        c.call("start_recording", dict(window_id=other.wid), fail=True)
    assert c.call("list_windows")["windows"] == []

with Fixture() as disappearing:
    client = Client("--output-dir", root, "--allow-window", str(disappearing.wid))
    client.init()
    client.call("start_recording", dict(window_id=disappearing.wid, out="gone.mp4"))
    time.sleep(.25)
try:
    time.sleep(.5)
    interrupted = client.call("stop_recording")
    assert interrupted.get("warning") and interrupted["duration_s"] < 1
    verify("Closed window saves only the earlier frames", interrupted)
finally:
    client.close()
assert not list(root.glob(".clot.*")) and not list(root.glob("*.json")), "staging or trace leak"
proof = dict(binary_sha256=evidence.sha(BIN), macos=doctor["macos"], checks=checks)
(root / "results.json").write_text(json.dumps(proof, indent=2)+"\n")
print(f"ok • unapproved and closed windows fail safely • evidence in {root.name}/results.json")
