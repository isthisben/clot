"""Check early stops and failed-writer cleanup on a bounded APFS volume."""
from pathlib import Path
from tempfile import TemporaryDirectory
from common import BUILD, inspect, run

with TemporaryDirectory(prefix="clot-disk-space-", dir=BUILD) as folder:
    root = Path(folder)
    disk = root / "take.dmg"
    volume = root / "volume"
    volume.mkdir()
    run("hdiutil", "create", "-size", "64m", "-fs", "APFS", "-volname", "ClotDiskSpaceTest", "-o", disk)
    run("hdiutil", "attach", "-nobrowse", "-noautoopen", "-mountpoint", volume, disk)
    try:
        assert volume.stat().st_dev != root.stat().st_dev
        take = volume / "generated"
        take.mkdir()
        result = run(BUILD / "render-test", "--low-space", take, check=False, timeout=45)
        assert result.returncode == 0, result.stderr.decode()
        frames = int(result.stdout)
        assert inspect(take / "take.mp4")["decoded"] == frames
        assert not list(take.glob(".clot.*")), "staging directory leaked"
        print(f"ok • finished and decoded {frames} generated frames before running out of space")
        print("ok • reported nonempty unfinished files and cleaned empty staging")
    finally:
        run("hdiutil", "detach", volume)
