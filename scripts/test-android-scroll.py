#!/usr/bin/env python3
"""Check short pages on an empty, foreground debug app (API 37 emulator, 1080x2400, 420 dpi)."""

import os
import struct
import subprocess
import time
import xml.etree.ElementTree as ET

APP = "com.memolight.android"
WIDTH, HEIGHT = 1080, 2400


def adb(*args):
    return subprocess.check_output(["adb", *args], timeout=15)


def shell(*args):
    return adb("shell", *args).decode().strip()


def foreground():
    assert APP + "/" in shell("dumpsys window | grep mCurrentFocus"), "Bring the debug app to the foreground"
    return int(shell("pidof", APP))


def frame():
    raw = adb("exec-out", "screencap")
    width, height, fmt, _ = struct.unpack_from("<IIII", raw)
    assert (width, height, fmt) == (WIDTH, HEIGHT, 1) and len(raw) == 16 + width * height * 4
    # Exclude the clock and gesture bar. Compare page content and bottom navigation separately.
    pixels = memoryview(raw)[16:].cast("I")
    return pixels[WIDTH * 220:WIDTH * 2070], pixels[WIDTH * 2130:WIDTH * 2310]


def check_drag(page, delta, pid):
    assert foreground() == pid
    before, nav = frame()
    with subprocess.Popen(["adb", "shell", "input", "swipe", "566", "1050", "566", str(1050 + delta), "3400"]) as drag:
        time.sleep(1.4)
        held, held_nav = frame()
        assert drag.poll() is None, "Missed the drag capture window"
        assert drag.wait(timeout=6) == 0
    time.sleep(1.1)
    after, after_nav = frame()
    assert foreground() == pid
    changed = sum(a != b for a, b in zip(before, held))
    assert changed > 300, (page, delta, "missing feedback")
    assert before == after, (page, delta, "did not settle at original position")
    assert nav == held_nav == after_nav, (page, delta, "navigation moved")
    print(page, delta, changed, "pixels changed, returned exactly", flush=True)


def main():
    if not __debug__ or not os.environ.get("ANDROID_SERIAL", "").startswith("emulator-"):
        raise SystemExit("Use python3 without -O and select a clean test emulator with ANDROID_SERIAL")
    assert shell("wm density") == "Physical density: 420"
    assert shell("wm size") == "Physical size: 1080x2400"
    pid = foreground()
    for x, title, marker in [(135, "备份", "扫描配对码"), (405, "备份库", "还没有备份的照片"),
                             (945, "设置", "保存公网中继")]:
        assert foreground() == pid
        shell("input", "tap", str(x), "2245")
        time.sleep(0.6)
        xml = shell('file=$(mktemp /data/local/tmp/memolight.XXXXXX) || exit 1; '
                    'trap \'rm -f "$file"\' EXIT; uiautomator dump "$file" >/dev/null && cat "$file"')
        tree = ET.fromstring(xml)
        labels = {item.get("text") for item in tree.iter("node")}
        assert marker in labels and not any(item.get("scrollable") == "true" for item in tree.iter("node")), title
        for delta in (725, -725):
            check_drag(title, delta, pid)


if __name__ == "__main__":
    main()
