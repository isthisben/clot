#!/usr/bin/env python3
"""What clot promises on Linux, checked without a desktop: a stand-in screen
sharing portal records every request, and PipeWire supplies a generated picture
and a steady tone. Run it on a bus of its own, so it never meets a real portal:

    dbus-run-session -- /usr/bin/python3 tests/contract.py [case ...]

Needs python3-gi, GStreamer's PipeWire plugin, wireplumber and ffmpeg."""
import json, os, socket, stat, struct, subprocess, sys, tempfile, threading, time, wave
import math
import gi
gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CLOT = os.path.abspath(os.environ.get("CLOT", f"{ROOT}/dist/clot"))
NAME, PATH = "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop"
HIDDEN, EMBEDDED, METADATA = 1, 2, 4
FPS = int(os.environ.get("CLOT_FPS", 60))  # without a GPU, 60 is too much to ask
XML = """<node><interface name="org.freedesktop.portal.ScreenCast">
<method name="CreateSession"><arg type="a{sv}" direction="in"/><arg type="o" direction="out"/></method>
<method name="SelectSources"><arg type="o" direction="in"/><arg type="a{sv}" direction="in"/><arg type="o" direction="out"/></method>
<method name="Start"><arg type="o" direction="in"/><arg type="s" direction="in"/><arg type="a{sv}" direction="in"/><arg type="o" direction="out"/></method>
<method name="OpenPipeWireRemote"><arg type="o" direction="in"/><arg type="a{sv}" direction="in"/><arg type="h" direction="out"/></method>
<property name="version" type="u" access="read"/><property name="AvailableCursorModes" type="u" access="read"/>
<property name="AvailableSourceTypes" type="u" access="read"/></interface></node>"""


class Portal:
    """Approves everything and remembers what it was asked for."""
    def __init__(self, node):
        self.node, self.cursors, self.saves, self.asked, self.count = node, 7, True, [], 0
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        owned = self.bus.call_sync("org.freedesktop.DBus", "/", "org.freedesktop.DBus", "NameHasOwner", GLib.Variant("(s)", (NAME,)), None, 0, 5000, None)
        if owned.unpack()[0]: sys.exit("A real portal is on this bus. Use dbus-run-session.")
        face = Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0]
        self.bus.register_object(PATH, face, self.call, self.get, None)
        Gio.bus_own_name_on_connection(self.bus, NAME, 0, None, None)
        threading.Thread(target=GLib.MainLoop().run, daemon=True).start()

    def get(self, bus, sender, path, face, name):
        return GLib.Variant("u", {"version": 5, "AvailableCursorModes": self.cursors, "AvailableSourceTypes": 3}[name])

    def call(self, bus, sender, path, face, method, args, reply):
        if method == "OpenPipeWireRemote":
            s = socket.socket(socket.AF_UNIX); s.connect(os.environ["XDG_RUNTIME_DIR"] + "/pipewire-0")
            fds = Gio.UnixFDList.new(); fds.append(s.fileno())
            return reply.return_value_with_unix_fd_list(GLib.Variant("(h)", (0,)), fds)
        options = args.unpack()[-1]; self.count += 1
        request = f"{PATH}/request/{sender[1:].replace('.', '_')}/{options['handle_token']}"
        results = {}
        if method == "CreateSession": results = {"session_handle": GLib.Variant("s", f"{PATH}/session/s{self.count}")}
        if method == "SelectSources": self.asked.append(options); self.session = sender, args.unpack()[0]
        if method == "Start":
            stream = (self.node, {"size": GLib.Variant("(ii)", (640, 400)), "source_type": GLib.Variant("u", 2)})
            results = {"streams": GLib.Variant("a(ua{sv})", [stream])}
            if self.saves and self.asked[-1].get("persist_mode"): results["restore_token"] = GLib.Variant("s", f"token-{self.count}")
        reply.return_value(GLib.Variant("(o)", (request,)))
        bus.emit_signal(sender, request, "org.freedesktop.portal.Request", "Response", GLib.Variant("(ua{sv})", (0, results)))


    def end_sharing(self):
        """What the desktop does when its own "stop sharing" button is pressed."""
        self.bus.emit_signal(*self.session, "org.freedesktop.portal.Session", "Closed", GLib.Variant("(a{sv})", ({},))); self.bus.flush_sync()


class Server:
    def __init__(self, folder, *flags):
        self.p = subprocess.Popen([CLOT, "mcp", "--output-dir", folder, *flags], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.replies, self.n, self.news = {}, 0, threading.Condition()
        self.ear = threading.Thread(target=self.listen, daemon=True); self.ear.start()

    def listen(self):
        for line in self.p.stdout:
            r = json.loads(line)
            with self.news: self.replies.setdefault(json.dumps(r["id"]), []).append(r); self.news.notify_all()

    def write(self, text): self.p.stdin.write(text + "\n"); self.p.stdin.flush()
    def send(self, id, tool, args={}):
        self.write('{"jsonrpc":"2.0","id":%s,"method":"tools/call","params":%s}' % (id, json.dumps({"name": tool, "arguments": args})))
    def reply(self, id, seconds=15):
        """The one reply to an id, or None if none came."""
        key = json.dumps(json.loads(id))
        with self.news:
            self.news.wait_for(lambda: key in self.replies, seconds)
            found = self.replies.pop(key, [None])
        assert len(found) == 1, found
        return found[0] and found[0]["result"]["structuredContent"]
    def __call__(self, tool, **args):
        self.n += 1; self.send(f'"call-{self.n}"', tool, args); return self.reply(f'"call-{self.n}"')
    def pick(self): return self("list_windows", pick=True)["windows"][0]["window_id"]
    def close(self):
        self.p.stdin.close(); assert self.p.wait(15) == 0
        self.ear.join(5); assert not self.replies, f"replies nobody expected: {self.replies}"


def record(folder, name, *flags, seconds=.5):
    if "--fps" not in flags: flags += ("--fps", str(FPS))
    p = subprocess.run([CLOT, "record", "--duration", str(seconds), "--json", "--out", f"{folder}/{name}.mp4", *flags], capture_output=True, text=True, timeout=60)
    return json.loads(p.stdout), p.stderr


# ---- Cases. Each returns one line of what it saw.
def private_files(portal, folder):
    """A take is private to this user while it is written and after it is saved."""
    os.umask(0o022)  # the usual one, which would leave files readable by everyone
    s = Server(folder); r = s("start_recording", window_id=s.pick(), fps=FPS, out="private.mp4"); assert "error" not in r, r
    time.sleep(1)
    exposed, seen = [], []
    for base, dirs, files in os.walk(folder):
        for f in files:
            mode = stat.S_IMODE(os.stat(f"{base}/{f}").st_mode); seen.append(f"{mode:04o}")
            if mode & 0o077: exposed.append(f)
    r = s("stop_recording"); assert "error" not in r, r
    s.close()
    saved = stat.S_IMODE(os.stat(r["path"]).st_mode)
    line = f"while recording {', '.join(seen)}; saved {saved:04o}; left behind {sorted(os.listdir(folder))}"
    assert seen and not exposed and saved == 0o600 and os.listdir(folder) == ["private.mp4"], line
    return line


def late_collision(portal, folder):
    """A file that takes the name during the take survives, and so does the take."""
    s = Server(folder); r = s("start_recording", window_id=s.pick(), fps=FPS, out="taken.mp4"); assert "error" not in r, r
    open(f"{folder}/taken.mp4", "w").write("someone else's"); time.sleep(.3)
    r = s("stop_recording"); s.close(); assert "error" not in r, r
    kept = open(f"{folder}/taken.mp4", "rb").read(); mode = stat.S_IMODE(os.stat(r["path"]).st_mode); frames = int(subprocess.run(["ffprobe", "-v", "error", "-count_packets", "-show_entries", "stream=nb_read_packets", "-of", "csv=p=0", r["path"]],
                                                     capture_output=True, text=True, check=True).stdout)
    line = f"recovered: {r.get('recovered')}, take {mode:04o} with {frames} frames, other file intact: {len(kept) == 14}, files: {len(os.listdir(folder))}"
    assert r.get("recovered") and kept == b"someone else's" and mode == 0o600 and frames == r["frames"] and len(os.listdir(folder)) == 2, line
    return line


def overlapping_requests(portal, folder):
    """A second record_demo is refused at once, and the first still gets its reply."""
    s = Server(folder); began = time.time()
    s.send("1", "record_demo", {"window_id": s.pick(), "duration": 2, "fps": FPS, "out": "first.mp4"}); time.sleep(.4)
    s.send('"second"', "record_demo", {"window_id": portal.node, "out": "second.mp4"})
    second = s.reply('"second"', 1); early = time.time() - began
    first = s.reply("1", 6)
    r = s("start_recording", window_id=s.pick(), fps=FPS, out="third.mp4"); assert "error" not in r, r
    s.send("4", "record_demo", {"window_id": portal.node}); fourth = s.reply("4", 1); third = s("stop_recording"); s.close()
    line = f"second: {second} after {early:.1f} s; first: {first and first.get('frames')} frames; during start_recording: {fourth}"
    assert second and "already active" in second["error"] and fourth and "already active" in fourth["error"], line
    assert first and first["frames"] == 2 * FPS and first["path"].endswith("first.mp4") and third["path"].endswith("third.mp4"), line
    return line


def cancelled_requests(portal, folder):
    """A cancel matches its request by JSON value, and nothing else."""
    s, seen, wrong = Server(folder), [], []
    for sent, cancel, same in [('"take"', '"take"', True), (r'"caf\u00e9"', '"café"', True), (r'"a\/b"', '"a/b"', True), ("7", "7.0", True), ("120", "1.2e2", True),
                               ("7", '"7"', False), ('"a"', '"b"', False), ("9007199254740993", "9007199254740992", False),
                               ("0", "false", False), ("0", "null", False), ("0", "[]", False), ("1e2147483649", "1e2147483650", False)]:
        s.send(sent, "record_demo", {"window_id": s.pick(), "fps": FPS, "duration": 1}); time.sleep(.3)
        s.write('{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":%s}}' % cancel)
        reply = s.reply(sent, .3 if same else 5); frames = s("stop_recording").get("frames") if reply is None else reply.get("frames")
        # Stopped: no reply, and a short take. Untouched: the reply, with the whole take.
        got = "stopped" if reply is None and frames and frames < .8 * FPS else "finished" if reply and frames == FPS else f"{reply}, {frames} frames"
        seen.append(f"{sent} by {cancel}: {got}")
        if got != ("stopped" if same else "finished"): wrong.append(seen[-1])
    s.close()
    assert not wrong, "wrong: " + "; ".join(wrong)
    return "; ".join(seen)


def loudness(path, n=2400):
    """Whether the steady tone can be heard in each block of n samples."""
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-f", "s16le", "-ac", "1", "-ar", "48000", "-"], capture_output=True, check=True).stdout
    loud = []
    for i in range(0, len(raw) // 2 - n + 1, n):
        block = struct.unpack_from(f"<{n}h", raw, i * 2); loud.append(math.sqrt(sum(v * v for v in block) / n) > 1000)
    return loud


def sound_at_low_rates(portal, folder):
    """A steady tone stays whole at every frame rate, and ends when the take does."""
    kept = {}
    for fps in (1, 2, 3, 5, 10, FPS):
        r, _ = record(folder, f"fps-{fps}", "--fps", str(fps), "--audio", "system", seconds=5); assert "error" not in r, r
        loud = loudness(r["path"])[5:]  # the first quarter second is the sound stream starting
        assert len(loud) > 90, len(loud); kept[fps] = round(100 * sum(loud) / len(loud))
    s = Server(folder); r = s("start_recording", window_id=s.pick(), fps=1, audio="system", out="stopped.mp4"); assert "error" not in r, r
    time.sleep(2.3); r = s("stop_recording"); s.close(); stopped = r["record_s"]
    loud = loudness(r["path"], 480); end = (max(i for i, v in enumerate(loud) if v) + 1) / 100
    line = f"tone kept: {', '.join(f'{k} fps {v}%' for k, v in kept.items())}; stopped at {stopped:.2f} s of a {r['duration_s']:.0f} s movie, last sound at {end:.2f} s"
    assert min(kept.values()) == 100 and abs(end - stopped) <= .04, line  # AAC smears an edge by about 20 ms
    return line


def sound_ends_with_sharing(portal, folder):
    """Ending sharing from the desktop ends the take and its sound there and then, even between slow frames."""
    seen, wrong = [], []
    for name, tool, args, wait in (("early", "start_recording", {}, .2), ("later", "start_recording", {}, 1.6), ("last frame", "record_demo", {"duration": 1}, .4)):
        s = Server(folder); out = name.replace(" ", "-") + ".mp4"
        s.send("1", tool, {"window_id": s.pick(), "fps": 1, "audio": "system", "out": out, **args})
        if tool == "start_recording": assert "error" not in s.reply("1")
        else:
            for _ in range(1000):
                if any(f.startswith(".clot") for f in os.listdir(folder)): break
                time.sleep(.005)
            time.sleep(.3)  # until the first frame
        began = time.time(); time.sleep(wait); portal.end_sharing(); closed = time.time() - began
        r = s.reply("1", 5) if tool == "record_demo" else (time.sleep(.6), s("stop_recording"))[1]
        s.close(); assert "error" not in r, r
        loud = loudness(r["path"], 480); end = (max((i for i, v in enumerate(loud) if v), default=-1) + 1) / 100
        seen.append(f"{name}: sharing ended {r['record_s'] if tool == 'record_demo' else closed:.2f} s in, last sound at {end:.2f} s of {r['duration_s']:.0f} s, {r.get('warning')}")
        if tool == "record_demo": ok = abs(end - r["record_s"]) <= .04 and r["record_s"] < .95  # the start is not known to the client
        else: ok = abs(end - closed) <= .06 and abs(r["record_s"] - closed) < .06
        if not ok or "stopped from the desktop" not in r.get("warning", ""): wrong.append(f"{seen[-1]} (record_s {r['record_s']})")
    assert not wrong, "; ".join(wrong)
    return "; ".join(seen)


def permission_is_opt_in(portal, folder):
    """Only --remember saves a permission, and only --again uses it."""
    token = os.environ["XDG_STATE_HOME"] + "/clot/window.token"; seen = []
    def saved(): return open(token).read() if os.path.exists(token) else None
    def take(name, *flags):
        portal.asked = []; r, err = record(folder, name, *flags)
        ask = portal.asked[-1] if portal.asked else None
        seen.append(f"{' '.join(flags) or 'plain'}: " + (r.get("error") or f"persist_mode {ask.get('persist_mode', 0)}, token {'saved' if saved() else 'none'}"))
        return r, ask, err
    line = lambda: "; ".join(seen)
    r, ask, _ = take("1"); assert "error" not in r and not ask.get("persist_mode") and not saved(), line()
    r, ask, _ = take("2", "--again"); assert "error" in r and ask is None, line()
    r, ask, _ = take("3", "--remember"); first = saved(); assert ask["persist_mode"] == 2 and "restore_token" not in ask and first, line()
    assert stat.S_IMODE(os.stat(token).st_mode) == 0o600
    r, ask, _ = take("4"); assert not ask.get("persist_mode") and saved() == first, line()
    r, ask, _ = take("5", "--again"); assert ask["restore_token"] == first and saved() and saved() != first, line()
    r, ask, _ = take("display", "--display", "--remember"); assert os.path.exists(token.replace("window", "display")) and ask["types"] == 1, line()
    portal.saves = False
    r, ask, err = take("6", "--remember"); assert "error" not in r and not saved() and "not saved" in err, line()
    portal.saves = True; take("7", "--remember"); assert saved(), line()
    os.chmod(os.path.dirname(token), 0o500)  # the new choice cannot be written, and the old one must not come back
    r, ask, err = take("8", "--remember"); os.chmod(os.path.dirname(token), 0o700); assert "error" not in r and not saved() and "not saved" in err, line()
    r, ask, _ = take("9", "--again"); assert "error" in r and ask is None, line()
    take("10", "--remember"); portal.saves = False
    r, ask, err = take("11", "--again"); assert "error" not in r and not saved() and "not saved" in err, line()  # a token works once
    portal.saves = True; take("12", "--remember")
    for flags, pick, mode in (((), True, 0), (("--remember",), True, 2), (("--again",), False, 2), (("--again",), True, 0), (("--again", "--remember"), True, 2)):
        portal.asked = []; before = saved(); s = Server(folder, *flags); r = s("list_windows", **({"pick": True} if pick else {})); s.close()
        ask = portal.asked[-1]; got = ask.get("persist_mode", 0); seen.append(f"mcp {' '.join(flags) or 'plain'}{', pick' if pick else ''}: persist_mode {got}")
        assert r["windows"] and got == mode and ask.get("restore_token") == (None if pick else before) and (saved() != before) == (mode == 2) and saved(), line()
    return line()


def no_demo_is_offered(portal, folder):
    """The catalog and the help text only offer what Linux accepts."""
    s = Server(folder); s.write('{"jsonrpc":"2.0","id":"list","method":"tools/list"}')
    with s.news: s.news.wait_for(lambda: '"list"' in s.replies, 5)
    text = json.dumps(s.replies.pop('"list"')[0]["result"]); tools = {t["name"]: t for t in json.loads(text)["tools"]}
    refused = s("record_demo").get("error"); s.close()
    needs = {n: tools[n]["inputSchema"].get("required") for n in ("start_recording", "record_demo")}
    helped = [l.strip() for l in subprocess.run([CLOT, "--help"], capture_output=True, text=True).stdout.splitlines() if "clot demo" in l]
    line = f"demo option: {'demo' in tools['start_recording']['inputSchema']['properties']}, AppKit mentioned: {'AppKit' in text}, required: {needs}, help: {helped}"
    assert len(tools) == 6 and "AppKit" not in text and "demo=true" not in text and "demo" not in tools["start_recording"]["inputSchema"]["properties"], line
    assert all(v == ["window_id"] for v in needs.values()) and refused and all("macOS" in l for l in helped), line
    return line


def pointer_stays_out(portal, folder):
    """A take without a pointer never accepts a picture that has one painted in."""
    names = {None: "none", HIDDEN: "hidden", EMBEDDED: "embedded", METADATA: "metadata"}; seen, wrong = [], []
    def check(what, offered, error, expected):
        got = names[portal.asked[-1].get("cursor_mode")] if portal.asked else "refused"
        assert bool(error) == (got == "refused"), (what, offered, error)
        seen.append(f"{what} offered {offered}: {got}")
        if got != expected: wrong.append(f"{seen[-1]}, not {expected}")
    for offered, person, nobody in ((HIDDEN | EMBEDDED | METADATA, "metadata", "hidden"), (EMBEDDED | METADATA, "metadata", "metadata"),
                                    (HIDDEN | EMBEDDED, "embedded", "hidden"), (EMBEDDED, "embedded", "refused")):
        portal.cursors = offered
        portal.asked = []; r, _ = record(folder, f"person-{offered}", seconds=.2); check("person", offered, r.get("error"), person)
        portal.asked = []; r, _ = record(folder, f"nobody-{offered}", "--no-pointer", seconds=.2); check("--no-pointer", offered, r.get("error"), nobody)
        portal.asked = []; s = Server(folder); r = s("list_windows", pick=True); s.close(); check("agent", offered, r.get("error"), nobody)
    assert not wrong, "; ".join(wrong)
    return "; ".join(seen)


def full_disk(portal, folder):
    """A take on a filling disk ends early and plays. One that loses its last bytes keeps what was written."""
    small = f"{folder}/small"; os.mkdir(small)
    def sudo(*args): return subprocess.run(["sudo", "-n", *args], capture_output=True).returncode == 0
    if not sudo("mount", "-t", "tmpfs", "-o", "size=12m,mode=777", "none", small): return "skipped, mounting a small disk needs sudo"
    def fill(leave):
        v = os.statvfs(small)
        with open(f"{small}/ballast", "wb", buffering=0) as f:
            left = max(0, v.f_bavail * v.f_frsize - leave)
            try:
                while left > 0: left -= f.write(bytes(min(left, 1 << 20)))
            except OSError: pass
    def start(name):
        p = subprocess.Popen([CLOT, "record", "--fps", str(FPS), "--duration", "20", "--json", "--out", f"{small}/{name}.mp4"], stdout=subprocess.PIPE, text=True)
        time.sleep(3); assert p.poll() is None, p.communicate()[0]
        return p
    try:
        p = start("early"); fill(6 << 20); early = json.loads(p.communicate(timeout=30)[0]); assert "error" not in early, early
        frames = int(subprocess.run(["ffprobe", "-v", "error", "-count_frames", "-show_entries", "stream=nb_read_frames", "-of", "csv=p=0", early["path"]],
                                    capture_output=True, text=True, check=True).stdout)
        refused, _ = record(small, "refused"); clean = sorted(os.listdir(small))
        os.unlink(f"{small}/ballast"); os.unlink(early["path"])
        p = start("lost"); fill(0); lost = json.loads(p.communicate(timeout=30)[0]); kept = lost.get("staging_path")
        size = os.path.getsize(f"{kept}/take.mp4") if kept else 0
    finally: sudo("umount", small)
    line = f"early: {frames} frames, {early.get('warning')}; no room: {refused.get('error')}; suddenly full: {lost.get('error')}, {size} bytes kept"
    assert "disk space" in early.get("warning", "") and 0 < frames == early["frames"] < 20 * FPS, line
    assert "disk space" in refused.get("error", "") and clean == ["ballast", "early.mp4"] and lost.get("error") and size, line
    return line


CASES = [private_files, late_collision, overlapping_requests, cancelled_requests, sound_at_low_rates, sound_ends_with_sharing, permission_is_opt_in, no_demo_is_offered, pointer_stays_out, full_disk]

if __name__ == "__main__":
    space = tempfile.TemporaryDirectory(prefix="clot-contract-", ignore_cleanup_errors=True); home, children = space.name, []
    for key, name in dict(XDG_RUNTIME_DIR="run", XDG_CONFIG_HOME="config", XDG_STATE_HOME="state").items():
        os.environ[key] = f"{home}/{name}"; os.makedirs(os.environ[key], 0o700)
    os.environ.pop("CLOT_TEST_NODE", None)
    def put(path, text):
        path = f"{home}/config/{path}"; os.makedirs(os.path.dirname(path), exist_ok=True); open(path, "w").write(text)
    # A silent speaker, and no real sound cards or cameras (WirePlumber 0.4, then 0.5).
    put("pipewire/pipewire.conf.d/speaker.conf", """context.objects = [ { factory = adapter args = { factory.name = support.null-audio-sink
        node.name = speaker media.class = Audio/Sink audio.position = [ FL FR ] monitor.channel-volumes = true } } ]""")
    put("wireplumber/main.lua.d/51-none.lua", "alsa_monitor.enabled = false\nv4l2_monitor.enabled = false\nlibcamera_monitor.enabled = false\n")
    put("wireplumber/bluetooth.lua.d/51-none.lua", "bluez_monitor.enabled = false\n")
    put("wireplumber/wireplumber.conf.d/none.conf", "wireplumber.profiles = { main = { monitor.alsa = disabled monitor.bluez = disabled monitor.v4l2 = disabled monitor.libcamera = disabled } }")
    tone = f"{home}/tone.wav"
    with wave.open(tone, "wb") as w:
        w.setnchannels(2); w.setsampwidth(2); w.setframerate(48000)
        second = b"".join(struct.pack("<hh", *[int(12000 * math.sin(2 * math.pi * 440 * i / 48000))] * 2) for i in range(48000))
        w.writeframes(second * 300)
    log = open(f"{home}/log", "w")
    def run(*args): children.append(subprocess.Popen(args, stdout=log, stderr=log))
    try:
        run("pipewire"); time.sleep(.7); run("wireplumber"); time.sleep(1.5)
        run("gst-launch-1.0", "-q", "videotestsrc", "is-live=true", "!", "video/x-raw,format=BGRx,width=640,height=400,framerate=60/1", "!",
            "pipewiresink", "mode=provide", "stream-properties=props,node.name=picture,media.class=Video/Source")
        run("pw-play", tone)
        node = None
        for _ in range(300):  # GStreamer's first start looks at every plugin
            time.sleep(.2)
            for o in json.loads(subprocess.run(["pw-dump"], capture_output=True, text=True).stdout or "[]"):
                if ((o.get("info") or {}).get("props") or {}).get("node.name") == "picture": node = o["id"]
            if node: break
        if not node: sys.exit("the generated picture did not appear\n" + open(f"{home}/log").read()[-3000:])
        portal, failed = Portal(node), 0
        for case in CASES:
            if sys.argv[1:] and case.__name__ not in sys.argv[1:]: continue
            portal.cursors, portal.saves, portal.asked = 7, True, []
            with tempfile.TemporaryDirectory(dir=home) as folder:
                try: print("ok  ", case.__name__, "·", case(portal, folder), flush=True)
                except AssertionError as e: failed += 1; print("FAIL", case.__name__, "·", e, flush=True)
        sys.exit(failed != 0)
    finally:
        for p in reversed(children): p.kill(); p.wait()
        space.cleanup()
