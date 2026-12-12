"""The local Qwen4 profiles' single-slot snapshots and their scheduled cleanup."""
import contextlib
import os
from pathlib import Path
import re
import stat
import time

ROOT = Path(r"H:\Qwen4-35B-A3B\.cache\strata-sessions")
MODES = ("normal", "low-refusal")
TTL = 24 * 60 * 60
SNAPSHOT = "slot-0.session"
STAGING = "slot-0.pending"
NATIVE_TEMP = re.compile(r"\.slot-0\.pending\.[0-9a-f]{16}\.tmp")


def checked(path, *, directory=False):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    linked = getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
    if linked or not (stat.S_ISDIR(info.st_mode) if directory else
                      stat.S_ISREG(info.st_mode) and info.st_nlink == 1):
        raise OSError(f"unexpected link or file type: {path}")
    return info


def check_parents(path):
    for parent in reversed((path, *path.parents)):
        checked(parent, directory=True)


class Session:
    def __init__(self, mode, port, root=ROOT):
        if mode not in MODES or type(port) is not int or not 1 <= port <= 65535:
            raise ValueError("invalid Qwen4 session mode or port")
        self.folder = root / mode / f"port-{port}"
        self.file = self.folder / SNAPSHOT
        self.staging = self.folder / STAGING
        self.event = "empty"
        self.saved_stat = None
        self.dirty = False

    @contextlib.contextmanager
    def locked(self):
        import msvcrt
        check_parents(self.folder)
        self.folder.mkdir(parents=True, exist_ok=True)
        lock = self.folder / ".lock"
        checked(lock)
        with lock.open("a+b") as f:
            # Windows byte-range locks work past EOF and are released on process exit.
            f.seek(0)
            msvcrt.locking(f.fileno(), msvcrt.LK_LOCK, 1)
            try:
                yield
            finally:
                f.seek(0)
                msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)

    def expire(self, path):
        info = checked(path)
        if info and time.time() - info.st_mtime >= TTL:
            path.unlink()
            return True
        return False

    def restore(self, engine):
        self.saved_stat = None
        self.dirty = False
        with self.locked():
            if self.expire(self.file):
                self.event = "expired"
                return
            info = checked(self.file)
            if info is None:
                self.event = "empty"
                return
            reply = engine.session_file("restore", str(self.file))
            if reply["tokens"] <= 0 or reply["bytes"] != info.st_size or not info.st_size:
                raise OSError("incomplete engine acknowledgement for session restore")
            os.utime(self.file)
            self.saved_stat = self.file.stat()
            self.event = "restored"

    def save(self, engine):
        if not self.dirty and self.saved_stat is None:
            return  # No generation or successful restore in this engine.
        with self.locked():
            previous = checked(self.file)
            if not self.dirty:
                old = self.saved_stat
                if time.time() - old.st_mtime >= TTL:
                    self.expire(self.file)
                    self.event = "expired"
                    return
                if (previous and os.path.samestat(old, previous)
                        and previous.st_mtime_ns == old.st_mtime_ns and previous.st_size == old.st_size):
                    return  # The last confirmed snapshot still holds the entire live slot.
            checked(self.staging)
            try:
                reply = engine.session_file("save", str(self.staging))
                info = checked(self.staging)
                if (not info or reply["tokens"] <= 0 or reply["bytes"] <= 0
                        or reply["bytes"] != info.st_size):
                    raise OSError("incomplete engine acknowledgement for session save")
                if self.dirty:
                    os.utime(self.staging)
                else:
                    # Recover a missing unchanged file without resetting its 24h clock.
                    os.utime(self.staging, ns=(old.st_atime_ns, old.st_mtime_ns))
                os.replace(self.staging, self.file)
                self.saved_stat = self.file.stat()
                self.event = "saved"
                self.dirty = False
            finally:
                if checked(self.staging):
                    self.staging.unlink()

    def cleanup(self):
        with self.locked():
            for path in self.folder.iterdir():
                if path.name in (SNAPSHOT, STAGING) or NATIVE_TEMP.fullmatch(path.name):
                    self.expire(path)


def cleanup(root=ROOT):
    check_parents(root)
    errors = []
    for mode in MODES:
        parent = root / mode
        try:
            if checked(parent, directory=True) is None:
                continue
            for folder in parent.iterdir():
                match = re.fullmatch(r"port-([1-9][0-9]{0,4})", folder.name)
                if match and int(match[1]) <= 65535:
                    try:
                        Session(mode, int(match[1]), root).cleanup()
                    except OSError as exc:
                        errors.append(str(exc))
        except OSError as exc:
            errors.append(str(exc))
    if errors:
        raise OSError(" / ".join(errors))


if __name__ == "__main__":
    cleanup()
