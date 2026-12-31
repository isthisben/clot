"""Generated surface smoke tests. Deliberately separate from live capture."""
from array import array
import math
from pathlib import Path
import subprocess
import wave
import tempfile
from common import BUILD, inspect, play, run

root = Path(tempfile.mkdtemp(prefix="media-", dir=BUILD))
run(BUILD / "exclusive-test", root)
print("ok • exclusive move on APFS", flush=True)
for fs, name, size in [("ExFAT", "clot-exfat", "16m"), ("MS-DOS FAT32", "clot-fat32", "64m")]:
    image, mount = root / f"{name}.dmg", root / name
    mount.mkdir()
    run("hdiutil", "create", "-size", size, "-fs", fs, "-volname", name, image)
    try:
        run("hdiutil", "attach", "-nobrowse", "-mountpoint", mount, image)
        run(BUILD / "exclusive-test", mount)
        print(f"ok • exclusive move on {fs}", flush=True)
    finally:
        subprocess.run(["hdiutil", "detach", mount], capture_output=True)
        image.unlink(missing_ok=True)
result = run(BUILD / "render-test", root, check=False)
assert result.returncode == 0, result.stderr.decode()
print(result.stdout.decode(), end="")
recovered, = root.glob("clot-recovered-*.mp4")
assert inspect(recovered)["decoded"] == 1 and recovered.stat().st_mode & 0o777 == 0o600
assert (root/"contested.mp4").read_bytes() == b"another writer"
cases = [(1920, 60, "avc1", 20), (3840, 30, "avc1", 20), (1920, 24, "hvc1", 20),
         (1920, 59, "avc1", 20), (1920, 1, "avc1", 1)]
for i, (w, fps, codec, count) in enumerate(cases):
    path = root / f"patch-{i}.mp4"
    report = inspect(path)
    assert (report["width"], report["fps"], report["codec"], report["decoded"]) == (w, fps, codec, count), report
    assert abs(report["duration_s"] - count/fps) < .00004, report
    playback = play(path)
    assert playback["frames_observed"] >= min(count, 15), playback
assert not list(root.glob(".clot.*")), "staging directory leaked"
print(f"ok • full decode, timestamps, normal-speed AVPlayer and staging cleanup ({root.name})")

# Verify the actual encoded mix, not just the input counts. The source on
# the left lasts from 100–700 ms, the mono mic covers both sides at 300–900 ms.
mix = root / "mix.m4a"
pcm = root / "mix.wav"
run(BUILD / "mix-test", mix)
run("/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@48000", "-c", 2, mix, pcm)
with wave.open(str(pcm)) as w:
    assert w.getnframes() == 48000
    samples = array("h", w.readframes(w.getnframes()))
assert max(map(abs, samples)) < 32767
for ms in (50, 200, 400, 600, 800, 950):
    for ch in (0, 1):
        segment = samples[(ms-20)*96+ch:(ms+20)*96:2]
        for freq in (500, 1000):
            expected = (300 < ms < 900) if freq == 500 else (ch == 0 and 100 < ms < 700)
            phase = 2 * math.pi * freq / 48000
            amplitude = 2 * math.hypot(*(sum(v * fn(phase * i) for i, v in enumerate(segment))
                                         for fn in (math.cos, math.sin))) / len(segment) / 32768
            assert abs(amplitude - (.45 if expected else 0)) < .025, (ms, ch, freq, amplitude)
print("ok • 44.1 kHz mono + 48 kHz stereo mix, pre-roll, overlap, gaps, tail and headroom")
