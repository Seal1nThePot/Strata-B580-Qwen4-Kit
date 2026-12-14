"""The local Qwen4 profiles' single-slot snapshots and their scheduled cleanup."""
from array import array
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import time

ROOT = Path(os.environ.get("STRATA_SESSION_ROOT") or (Path.cwd() / ".cache" / "strata-sessions"))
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
        self.tokens_file = self.folder / "slot-0.tokens.bin"
        self.staging = self.folder / STAGING
        self.event = "empty"
        self.saved_stat = None
        self.dirty = False
        self.multi = None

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
            if self.multi is not None:
                self.multi.load_live_tokens(self.tokens_file)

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
                if self.multi is not None:
                    self.multi.save_live_tokens(self.tokens_file)
            finally:
                if checked(self.staging):
                    self.staging.unlink()

    def cleanup(self):
        with self.locked():
            for path in self.folder.iterdir():
                if path.name in (SNAPSHOT, STAGING) or NATIVE_TEMP.fullmatch(path.name):
                    self.expire(path)
        if self.multi is not None:
            self.multi.cleanup()


def _lcp_len(a, b):
    n = min(len(a), len(b))
    i = 0
    # Fast chunked scan (256 tokens per step) before exact refinement
    step = 256
    while i + step <= n and a[i:i + step] == b[i:i + step]:
        i += step
    while i < n and a[i] == b[i]:
        i += 1
    return i


def _prefix_key(tokens):
    head = tokens[:256]
    buf = array("i", head).tobytes()
    return hashlib.sha256(buf).hexdigest()[:16]


def _write_tokens_bin(path, tokens):
    tmp = path.with_suffix(".tmp")
    data = array("i", tokens).tobytes()
    tmp.write_bytes(data)
    os.replace(tmp, path)


def _read_tokens_bin(path):
    if not path.is_file():
        return []
    arr = array("i")
    arr.frombytes(path.read_bytes())
    return arr.tolist()


class MultiSlotCache:
    """LRU multi-slot disk KV cache for switching between multiple long conversations."""

    def __init__(self, session_folder, max_slots=5, min_tokens=8192, min_gain=4096):
        self.root = Path(session_folder) / "lru-slots"
        self.index_path = self.root / "index.json"
        self.max_slots = max(1, int(max_slots))
        self.min_tokens = max(1024, int(min_tokens))
        self.min_gain = max(512, int(min_gain))
        self.live_tokens = []
        self._tokens_cache = {}  # slot_id -> list[int]

    def load_live_tokens(self, path):
        try:
            toks = _read_tokens_bin(Path(path))
            if toks:
                self.live_tokens = toks
        except Exception:
            pass

    def save_live_tokens(self, path):
        try:
            if self.live_tokens:
                _write_tokens_bin(Path(path), self.live_tokens)
        except Exception:
            pass

    def _load_index(self):
        if not self.index_path.is_file():
            return []
        try:
            data = json.loads(self.index_path.read_text(encoding="utf-8"))
            if isinstance(data, list):
                return data
        except Exception:
            pass
        return []

    def _save_index(self, entries):
        self.root.mkdir(parents=True, exist_ok=True)
        tmp = self.index_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(entries, indent=2), encoding="utf-8")
        os.replace(tmp, self.index_path)

    def _slot_tokens(self, slot_id):
        if slot_id in self._tokens_cache:
            return self._tokens_cache[slot_id]
        p = self.root / f"{slot_id}.tokens.bin"
        toks = _read_tokens_bin(p)
        self._tokens_cache[slot_id] = toks
        return toks

    def _remove_slot_files(self, slot_id):
        self._tokens_cache.pop(slot_id, None)
        for suffix in (".session", ".pending", ".tokens.bin"):
            p = self.root / f"{slot_id}{suffix}"
            try:
                if p.exists():
                    p.unlink()
            except OSError:
                pass

    def cleanup(self):
        if not self.root.is_dir():
            return
        now = time.time()
        entries = self._load_index()
        kept = []
        for e in entries:
            sid = e.get("id", "")
            sp = self.root / f"{sid}.session"
            tp = self.root / f"{sid}.tokens.bin"
            if not sp.is_file() or not tp.is_file() or (now - sp.stat().st_mtime >= TTL):
                self._remove_slot_files(sid)
            else:
                kept.append(e)
        kept.sort(key=lambda x: x.get("updated_at", 0), reverse=True)
        for old in kept[self.max_slots:]:
            self._remove_slot_files(old.get("id", ""))
        self._save_index(kept[:self.max_slots])

    def _save_current_live(self, engine):
        if len(self.live_tokens) < self.min_tokens:
            return
        self.root.mkdir(parents=True, exist_ok=True)
        pkey = _prefix_key(self.live_tokens)
        sid = f"conv-{pkey}"
        sp = self.root / f"{sid}.session"
        staging = self.root / f"{sid}.pending"
        tp = self.root / f"{sid}.tokens.bin"
        t0 = time.perf_counter()
        try:
            if staging.exists():
                staging.unlink()
            reply = engine.session_file("save", str(staging))
            if not staging.is_file() or reply.get("tokens", 0) <= 0 or reply.get("bytes", 0) <= 0:
                raise OSError("incomplete engine ack for multi-slot save")
            os.replace(staging, sp)
            _write_tokens_bin(tp, self.live_tokens)
            self._tokens_cache[sid] = list(self.live_tokens)
            now = time.time()
            entries = [e for e in self._load_index() if e.get("id") != sid]
            entries.insert(0, {
                "id": sid,
                "n_tokens": len(self.live_tokens),
                "bytes": sp.stat().st_size,
                "updated_at": now,
            })
            entries.sort(key=lambda x: x.get("updated_at", 0), reverse=True)
            for old in entries[self.max_slots:]:
                self._remove_slot_files(old.get("id", ""))
            self._save_index(entries[:self.max_slots])
            dt = time.perf_counter() - t0
            print(f"[strata] multi-slot KV saved: {sid} ({len(self.live_tokens)} tokens, "
                  f"{sp.stat().st_size / 1048576:.1f} MiB) in {dt:.2f} s", flush=True)
        except Exception as exc:
            print(f"[strata] multi-slot KV save skipped ({sid}): {exc}", flush=True)
            try:
                if staging.exists():
                    staging.unlink()
            except OSError:
                pass

    def prepare_for_prompt(self, engine, prompt_ids):
        if not prompt_ids or not hasattr(engine, "session_file"):
            return
        mem_lcp = _lcp_len(self.live_tokens, prompt_ids) if self.live_tokens else 0
        # 1. If we are about to evict a long live conversation, snapshot it to disk first.
        if len(self.live_tokens) >= self.min_tokens:
            keep_thresh = max(self.min_gain, len(self.live_tokens) // 2)
            if mem_lcp < keep_thresh:
                self._save_current_live(engine)
        # 2. Check if any disk slot matches this prompt significantly better than live memory.
        if len(prompt_ids) < self.min_tokens or mem_lcp >= len(prompt_ids) - self.min_gain:
            return
        entries = self._load_index()
        if not entries:
            return
        best_entry = None
        best_lcp = mem_lcp
        best_tokens = None
        now = time.time()
        for e in entries:
            sid = e.get("id", "")
            sp = self.root / f"{sid}.session"
            if not sp.is_file() or (now - sp.stat().st_mtime >= TTL):
                continue
            toks = self._slot_tokens(sid)
            if not toks:
                continue
            lcp = _lcp_len(toks, prompt_ids)
            if lcp > best_lcp:
                best_lcp = lcp
                best_entry = e
                best_tokens = toks
        if best_entry is None or best_lcp < mem_lcp + self.min_gain:
            return
        sid = best_entry["id"]
        sp = self.root / f"{sid}.session"
        t0 = time.perf_counter()
        try:
            reply = engine.session_file("restore", str(sp))
            if reply.get("tokens", 0) <= 0:
                raise OSError("incomplete engine ack for multi-slot restore")
            os.utime(sp)
            self.live_tokens = list(best_tokens)
            # Bump LRU timestamp
            best_entry["updated_at"] = time.time()
            entries.sort(key=lambda x: x.get("updated_at", 0), reverse=True)
            self._save_index(entries[:self.max_slots])
            dt = time.perf_counter() - t0
            print(f"[strata] multi-slot KV restored: {sid} ({best_lcp:,}/{len(prompt_ids):,} "
                  f"prefix tokens matched, saved ~{best_lcp - mem_lcp:,} prefill tokens) in {dt:.2f} s", flush=True)
        except Exception as exc:
            print(f"[strata] multi-slot KV restore skipped ({sid}): {exc}", flush=True)

    def note_completed(self, prompt_ids, gen_ids):
        if prompt_ids is None:
            return
        self.live_tokens = list(prompt_ids) + list(gen_ids or ())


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
