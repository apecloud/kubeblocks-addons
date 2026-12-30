"""Retain only ProxySQL's numbered event segments on a single-writer volume."""
import gzip
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
import time


def retain(directory, count):
    if not 1 <= count <= 9999:
        raise ValueError("invalid archive count")
    files = sorted(p for p in directory.iterdir()
                   if re.fullmatch(r"events\.[0-9]{8}(?:\.gz)?", p.name)
                   and not p.is_symlink() and p.is_file())
    raw = [p for p in files if p.suffix != ".gz"]
    if not raw:
        return
    # ProxySQL allocates increasing IDs. Never touch the newest raw segment.
    active = raw[-1]
    names = {p.name for p in files}
    if active != files[-1] or any(p.name + ".gz" in names for p in raw):
        raise OSError("ambiguous event log sequence; refusing cleanup")
    for segment in raw[:-1]:
        before = segment.stat()
        if before.st_nlink != 1:
            raise OSError("unexpected link count")
        with tempfile.NamedTemporaryFile(dir=directory, delete=False) as tmp:
            path = Path(tmp.name)
        try:
            with segment.open("rb") as source, gzip.open(path, "wb") as target:
                shutil.copyfileobj(source, target)
            after = segment.stat()
            if (not os.path.samestat(before, after) or before.st_mtime_ns != after.st_mtime_ns
                    or before.st_size != after.st_size):
                raise OSError("segment changed during compression")
            os.link(path, segment.with_name(segment.name + ".gz"))
            segment.unlink()
        finally:
            path.unlink()
    archives = sorted(p for p in directory.glob("events.*.gz")
                      if re.fullmatch(r"events\.[0-9]{8}\.gz", p.name)
                      and p.name < active.name and not p.is_symlink() and p.is_file())
    for archive in archives[:-count]:
        archive.unlink()


if __name__ == "__main__":
    import fcntl

    root = Path("/var/log/proxysql")
    with (root / ".retention.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        while True:
            try:
                retain(root, int(sys.argv[1]))
            except OSError as error:
                print(f"event retention failed: {error}", file=sys.stderr)
            time.sleep(60)
