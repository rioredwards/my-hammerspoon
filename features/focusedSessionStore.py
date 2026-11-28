"""Read Claude session metadata for Hammerspoon's background focus tracker."""

import json
import math
from pathlib import Path
import sys


def recent_files(directory, cutoff, depth=0):
    for path in directory.iterdir():
        try:
            if depth < 2 and path.is_dir():
                yield from recent_files(path, cutoff, depth + 1)
            elif path.match("local_?*.json") and path.is_file() and path.stat().st_mtime >= cutoff:
                yield path
        except FileNotFoundError:
            # Claude can remove files and directories while the scan is running.
            continue


def metadata(path):
    try:
        data = json.loads(path.read_bytes())
    except (FileNotFoundError, IsADirectoryError, UnicodeError, ValueError):
        # Missing or partial writes should clear cached metadata for this path.
        return None
    if not isinstance(data, dict):
        return None

    focused_at = data.get("lastFocusedAt", 0)
    try:
        focused_at = float(focused_at)
    except (OverflowError, TypeError, ValueError):
        focused_at = 0
    if not math.isfinite(focused_at) or focused_at >= 253402300800000:
        focused_at = 0  # Outside the ISO datetime range used by the state file.

    session = {"focusedAt": focused_at}
    for source, target in (("title", "title"), ("cliSessionId", "session")):
        if isinstance(data.get(source), str):
            session[target] = data[source]
    return session


def main():
    paths = {Path(path) for path in json.loads(sys.stdin.readline())}
    if len(sys.argv) > 1:
        paths.update(recent_files(Path(sys.argv[1]), int(sys.argv[2])))

    sessions = {}
    for path in paths:
        session = metadata(path)
        if session is not None:
            sessions[str(path)] = session
    # Input can be large. The app only decodes this compact metadata response.
    print(json.dumps(sessions, separators=(",", ":")))


if __name__ == "__main__":
    main()
