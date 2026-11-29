"""Read Claude session metadata for Hammerspoon's background focus tracker."""

import fcntl
import json
import math
import os
from pathlib import Path
import stat
import sys


def session_files(directory, depth=0):
    for path in directory.iterdir():
        try:
            if depth < 2 and path.is_dir():
                yield from session_files(path, depth + 1)
            elif path.match("local_?*.json"):
                yield path
        except (FileNotFoundError, NotADirectoryError):
            # Claude can remove files and directories while the scan is running.
            continue


def metadata(contents):
    try:
        data = json.loads(contents)
    except (UnicodeError, ValueError):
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


def fingerprint(info):
    return [info.st_mtime_ns, info.st_ctime_ns, info.st_size, info.st_ino, info.st_dev]


def path_fingerprint(path, cutoff):
    try:
        info = path.stat()
    except (FileNotFoundError, NotADirectoryError):
        return None
    if stat.S_ISREG(info.st_mode) and info.st_mtime_ns >= cutoff:
        return fingerprint(info)
    return None


def valid_entry(entry):
    if not isinstance(entry, list) or len(entry) != 2:
        return False
    stamp, session = entry
    if not isinstance(stamp, list) or len(stamp) != 5 or not all(type(n) is int for n in stamp):
        return False
    if session is None:
        return True
    if not isinstance(session, dict):
        return False
    focused_at = session.get("focusedAt")
    return (
        type(focused_at) in (int, float)
        and -sys.float_info.max <= focused_at < 253402300800000
        and all(isinstance(value, str) for key, value in session.items() if key != "focusedAt")
        and session.keys() <= {"focusedAt", "title", "session"}
    )


def load_index(path):
    try:
        stored = json.loads(path.read_bytes())
    except (FileNotFoundError, UnicodeError, ValueError):
        return None
    if isinstance(stored, dict) and stored.get("v") == 1:
        files = stored.get("files")
        if isinstance(files, dict) and all(valid_entry(entry) for entry in files.values()):
            return files
    return None


def save_index(path, files):
    # The caller holds the lock throughout the read/update/replace transaction.
    tmp = path.with_name(path.name + ".tmp")
    with tmp.open("w", encoding="utf-8") as stream:
        json.dump({"v": 1, "files": files}, stream, separators=(",", ":"))
        stream.flush()
        os.fsync(stream.fileno())
    tmp.replace(path)


def read_session(path, previous, cutoff):
    # Check the open descriptor as well as the path so a rename across the open
    # cannot cache one file's contents with another file's fingerprint.
    for _ in range(2):
        stamp = path_fingerprint(path, cutoff)
        if stamp is None:
            return None
        if previous is not None and stamp == previous[0]:
            return previous
        try:
            with path.open("rb") as stream:
                if fingerprint(os.fstat(stream.fileno())) != stamp:
                    continue
                contents = stream.read()
                if fingerprint(os.fstat(stream.fileno())) != stamp:
                    continue
        except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
            continue
        if path_fingerprint(path, cutoff) == stamp:
            return [stamp, metadata(contents)]
    return None


def update_index(previous, root, cutoff, paths, scan):
    if scan:
        paths.update(session_files(root))
    # Watcher runs preserve untouched entries while pruning the same rolling
    # age window used by a full scan. A full scan also catches missed deletions.
    files = {} if scan else {name: entry for name, entry in previous.items() if entry[0][0] >= cutoff}
    sessions = {}
    for path in paths:
        name = str(path)
        entry = read_session(path, previous.get(name), cutoff)
        if entry is None:
            files.pop(name, None)
            continue
        files[name] = entry
        if entry[1] is not None:
            sessions[name] = entry[1]
    removed = sorted(name for name in previous if name not in files)
    return files, {"sessions": sessions, "removed": removed, "scanned": scan}


def main():
    # Consume the request before a CLI mismatch can close Hammerspoon's input pipe.
    paths = {Path(path) for path in json.loads(sys.stdin.readline())}
    index_path = Path(sys.argv[1])
    root = Path(sys.argv[2])
    cutoff = int(sys.argv[3]) * 1_000_000_000
    # Reload can overlap a worker started by the previous Lua configuration.
    with index_path.with_name(index_path.name + ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        previous = load_index(index_path)
        scan = previous is None or sys.argv[4:] == ["--scan"]
        files, response = update_index(previous or {}, root, cutoff, paths, scan)
        if files != previous:
            save_index(index_path, files)
    # Input can be large. The app only decodes this compact metadata response.
    print(json.dumps(response, separators=(",", ":")))


if __name__ == "__main__":
    main()
