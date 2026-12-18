#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""下载完成后自动解压压缩包（rar/7z/zip），校验成功后删除原压缩包。

解压出的音频会放到 downloads/<压缩包名>/ 顶层目录（扁平化、只保留可播放格式），
music-agent 会自动扫描入库；解压失败/加密/无受支持音频时保留原压缩包。
"""
import argparse
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import unicodedata

WORKDIR = os.path.dirname(os.path.abspath(__file__))
DOWNLOADS = os.path.join(WORKDIR, "downloads")
LOG_DIR = os.path.join(WORKDIR, "logs")
LOG_FILE = os.path.join(LOG_DIR, "archive_extract.log")
STATE_FILE = os.path.join(LOG_DIR, "archive_extract_state.json")
LOCK_FILE = os.path.join(LOG_DIR, "archive_extract.lock")
PID_FILE = os.path.join(WORKDIR, "archive_extract.pid")
TMP_ROOT = os.path.join(LOG_DIR, "extract_tmp")

Z7 = os.path.join(WORKDIR, ".tools/archives/usr/lib/p7zip/7z")
UNRAR = os.path.join(WORKDIR, ".tools/archives/usr/bin/unrar-nonfree")
UNZIP = shutil.which("unzip") or "/usr/bin/unzip"

ARCHIVE_EXTS = {".rar", ".7z", ".zip"}
AUDIO_EXTS = {".mp3", ".flac", ".wav", ".aac", ".m4a", ".ogg"}
FORMAT_PRIORITY = {".flac": 0, ".wav": 1, ".m4a": 2, ".aac": 3, ".ogg": 4, ".mp3": 5}
INVALID_RE = re.compile(r'[\x00-\x1f\x7f/\\:*?"<>|]')
TRACK_PREFIX_RE = re.compile(r'^\s*\d{1,3}(?:\s*[-._、)）\]]\s*|\s+)')

_stop = {"flag": False}


def log(msg):
    line = "[%s] %s" % (time.strftime("%F %T"), msg)
    try:
        print(line, flush=True)
    except Exception:
        pass
    os.makedirs(LOG_DIR, exist_ok=True)
    try:
        with open(LOG_FILE, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except Exception:
        pass


def sanitize_filename(name, max_bytes=180):
    name = unicodedata.normalize("NFC", name or "")
    name = INVALID_RE.sub("_", name).strip().strip(". ")
    if not name:
        name = "track"
    stem, ext = os.path.splitext(name)
    ext = ext.lower()
    if not stem:
        stem = "track"
    max_stem = max(16, max_bytes - len(ext.encode("utf-8")))
    while len(stem.encode("utf-8")) > max_stem:
        stem = stem[:-1]
    return stem.strip() + ext


def sanitize_dirname(name, max_bytes=170):
    name = unicodedata.normalize("NFC", name or "")
    name = INVALID_RE.sub("_", name).strip().strip(". ")
    if not name:
        name = "archive"
    while len(name.encode("utf-8")) > max_bytes:
        name = name[:-1]
    return name.strip() or "archive"


def load_state():
    if os.path.exists(STATE_FILE):
        try:
            with open(STATE_FILE, encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                return data
        except Exception:
            pass
    return {}


def save_state(state):
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False, indent=1)
    os.replace(tmp, STATE_FILE)


def choose_target_dir(archive_path):
    stem = os.path.splitext(os.path.basename(archive_path))[0]
    base = sanitize_dirname(stem)
    if base.isdigit():
        base += "_extracted"
    target = os.path.join(DOWNLOADS, base)
    n = 2
    while os.path.exists(target):
        suffix = "__%d" % n
        target = os.path.join(DOWNLOADS, base[: 150] + suffix)
        n += 1
    return target


def fix_unzip_names(raw_dir):
    """unzip 以 C locale 解压时非 UTF-8 文件名（多为 GBK）按原始字节落盘，这里还原成可读名称。"""
    used = set()
    for fn in os.listdir(raw_dir):
        src = os.path.join(raw_dir, fn)
        if not os.path.isfile(src):
            continue
        name = fn
        try:
            name.encode("utf-8")
        except UnicodeEncodeError:
            raw = os.fsencode(fn)
            decoded = None
            for enc in ("gb18030", "gbk", "big5"):
                try:
                    decoded = raw.decode(enc)
                    break
                except UnicodeDecodeError:
                    pass
            name = decoded if decoded else raw.decode("utf-8", "replace")
        name = sanitize_filename(os.path.basename(name))
        bstem, bext = os.path.splitext(name)
        cand = name
        i = 2
        while cand.lower() in used:
            cand = "%s (%d)%s" % (bstem, i, bext)
            i += 1
        used.add(cand.lower())
        dst = os.path.join(raw_dir, cand)
        if dst != src:
            os.replace(src, dst)


def clear_dir(path):
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(path, exist_ok=True)


def extract_archive(archive_path, raw_dir):
    ext = os.path.splitext(archive_path)[1].lower()
    if not os.path.exists(Z7):
        raise RuntimeError("解压工具不存在: %s" % Z7)
    cmd = [Z7, "x", "-y", "-p-", "-bso0", "-bsp0", "-o" + raw_dir, "--", archive_path]
    p = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, timeout=3600)
    text_out = p.stdout.decode("utf-8", "replace")
    if p.returncode == 0:
        return
    tail = " ".join(text_out.strip().splitlines()[-3:])[:300]

    if ext == ".rar" and os.path.exists(UNRAR):
        # rar 某些新特性/错误交给 unrar 兜底重试
        clear_dir(raw_dir)
        cmd2 = [UNRAR, "x", "-y", "-p-", "-o+", "-idq", archive_path, raw_dir + os.sep]
        p2 = subprocess.run(cmd2, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=3600)
        if p2.returncode == 0:
            return
        tail = " ".join(p2.stdout.decode("utf-8", "replace").strip().splitlines()[-3:])[:300]

    if ext == ".zip" and os.path.exists(UNZIP):
        # p7zip 16.02 不支持 Deflate64(zip method 9) 等 zip；系统 unzip 支持
        clear_dir(raw_dir)
        env = dict(os.environ)
        env["LC_ALL"] = "C"
        env["LANG"] = "C"
        cmd2 = [UNZIP, "-j", "-o", "-qq", archive_path, "-d", raw_dir]
        p2 = subprocess.run(cmd2, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=3600, env=env)
        if p2.returncode == 0:
            fix_unzip_names(raw_dir)
            return
        tail = " ".join(p2.stdout.decode("utf-8", "replace").strip().splitlines()[-3:])[:300]

    raise RuntimeError("解压失败(rc=%d): %s" % (p.returncode, tail))


def collect_audio(raw_dir, out_dir):
    """从解压目录挑出可播放音频，按同目录+同名只保留最高音质格式，扁平化到 out_dir。"""
    groups = {}
    for dirpath, dirnames, filenames in os.walk(raw_dir):
        dirnames[:] = sorted(d for d in dirnames if not d.startswith(".") and d != "__MACOSX")
        for fn in filenames:
            if fn.startswith("._") or fn in (".DS_Store", "Thumbs.db"):
                continue
            ext = os.path.splitext(fn)[1].lower()
            if ext not in AUDIO_EXTS:
                continue
            full = os.path.join(dirpath, fn)
            if os.path.islink(full) or not os.path.isfile(full):
                continue
            rel_in = os.path.relpath(full, raw_dir).replace(os.sep, "/")
            inner_dir = os.path.dirname(rel_in).lower()
            raw_stem = os.path.splitext(fn)[0]
            stem = unicodedata.normalize("NFC", raw_stem)
            clean_stem = TRACK_PREFIX_RE.sub("", stem).strip()
            if clean_stem:
                stem = clean_stem
            key = (inner_dir, stem.lower())
            prio = FORMAT_PRIORITY.get(ext, 9)
            prev = groups.get(key)
            if prev is None or prio < prev[0]:
                groups[key] = (prio, full, stem, ext)

    selected = sorted(groups.values(), key=lambda x: (x[1].lower(), x[0]))
    used = set()
    moved = []
    for _prio, full, stem, ext in selected:
        name = sanitize_filename(stem + ext)
        bstem, bext = os.path.splitext(name)
        candidate = name
        i = 2
        while candidate.lower() in used:
            candidate = "%s (%d)%s" % (bstem, i, bext)
            i += 1
        used.add(candidate.lower())
        dst = os.path.join(out_dir, candidate)
        try:
            os.replace(full, dst)
        except OSError:
            shutil.move(full, dst)
        moved.append((candidate, os.path.getsize(dst)))
    return moved


def process_archive(archive_path, state, keep_archive=False):
    rel = os.path.relpath(archive_path, DOWNLOADS)
    rel_key = rel.replace(os.sep, "/")
    try:
        st = os.stat(archive_path)
    except OSError as e:
        log("[extract] 跳过 %s: %s" % (rel_key, e))
        return False
    fingerprint = "%d:%d" % (st.st_size, st.st_mtime_ns)
    job_id = hashlib.sha1((rel_key + str(time.time())).encode("utf-8")).hexdigest()[:12]
    job_dir = os.path.join(TMP_ROOT, job_id)
    raw_dir = os.path.join(job_dir, "raw")
    out_dir = os.path.join(job_dir, "out")
    os.makedirs(raw_dir, exist_ok=True)
    os.makedirs(out_dir, exist_ok=True)
    log("[extract] 开始 %s (%.1fMB)" % (rel_key, st.st_size / 1e6))
    t0 = time.time()
    try:
        extract_archive(archive_path, raw_dir)
        moved = collect_audio(raw_dir, out_dir)
        if not moved:
            state[rel_key] = {
                "fingerprint": fingerprint, "status": "unsupported",
                "error": "压缩包内没有可播放音频(mp3/flac/wav/aac/m4a/ogg)",
                "ts": int(time.time()),
            }
            save_state(state)
            log("[extract] 跳过 %s: 没有可播放音频，保留原压缩包" % rel_key)
            return False

        target = choose_target_dir(archive_path)
        os.rename(out_dir, target)
        total_bytes = sum(sz for _, sz in moved)
        deleted = False
        if keep_archive:
            note = "按要求保留原压缩包"
        else:
            try:
                st2 = os.stat(archive_path)
                if (st2.st_size, st2.st_mtime_ns) != (st.st_size, st.st_mtime_ns):
                    note = "压缩包在解压期间发生变化，保留原压缩包"
                else:
                    os.remove(archive_path)
                    deleted = True
                    note = "已删除原压缩包"
            except OSError as e:
                note = "删除原压缩包失败: %s" % e
        state[rel_key] = {
            "fingerprint": fingerprint, "status": "done",
            "target": os.path.relpath(target, DOWNLOADS).replace(os.sep, "/"),
            "files": len(moved), "bytes": total_bytes, "deleted": deleted,
            "ts": int(time.time()),
        }
        save_state(state)
        log("[extract] 完成 %s -> %s 音频%d首 %.1fMB 耗时%.1fs，%s" % (
            os.path.basename(archive_path), os.path.relpath(target, DOWNLOADS),
            len(moved), total_bytes / 1e6, time.time() - t0, note))
        return True
    except Exception as e:
        err = str(e)[:300]
        prev = state.get(rel_key) or {}
        attempts = int(prev.get("attempts") or 0) + 1 if prev.get("fingerprint") == fingerprint else 1
        state[rel_key] = {
            "fingerprint": fingerprint, "status": "failed", "attempts": attempts,
            "error": err, "ts": int(time.time()),
        }
        save_state(state)
        log("[extract] 失败 %s: %s（保留原压缩包）" % (rel_key, err))
        return False
    finally:
        shutil.rmtree(job_dir, ignore_errors=True)


def find_ready(settle_seconds, state):
    now = time.time()
    found = []
    if not os.path.isdir(DOWNLOADS):
        return found
    root_abs = os.path.abspath(DOWNLOADS)
    for dirpath, dirnames, filenames in os.walk(DOWNLOADS):
        dirnames[:] = sorted(d for d in dirnames if not d.startswith("."))
        nested = os.path.abspath(dirpath) != root_abs
        has_part = any(f.endswith(".part") for f in filenames)
        for fn in filenames:
            ext = os.path.splitext(fn)[1].lower()
            if ext not in ARCHIVE_EXTS:
                continue
            if fn + ".part" in filenames:
                continue
            if nested and has_part:
                continue
            path = os.path.join(dirpath, fn)
            if os.path.islink(path):
                continue
            try:
                st = os.stat(path)
            except OSError:
                continue
            if not os.path.isfile(path) or st.st_size <= 0:
                continue
            if now - st.st_mtime < settle_seconds:
                continue
            rel = os.path.relpath(path, DOWNLOADS).replace(os.sep, "/")
            fp = "%d:%d" % (st.st_size, st.st_mtime_ns)
            entry = state.get(rel)
            if entry and entry.get("fingerprint") == fp:
                status = entry.get("status")
                if status in ("done", "unsupported"):
                    continue
                if status == "failed":
                    attempts = int(entry.get("attempts") or 0)
                    if attempts >= 3:
                        continue
                    if now - float(entry.get("ts") or 0) < min(300, 30 * attempts):
                        continue
            found.append((st.st_mtime, path, st))
    found.sort(key=lambda x: x[0], reverse=True)
    return [(p, st) for _, p, st in found]


def acquire_lock():
    os.makedirs(LOG_DIR, exist_ok=True)
    fh = open(LOCK_FILE, "a+")
    try:
        fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except IOError:
        fh.close()
        return None
    return fh


def write_pid():
    with open(PID_FILE + ".tmp", "w") as f:
        f.write(str(os.getpid()))
    os.replace(PID_FILE + ".tmp", PID_FILE)


def remove_pid():
    try:
        if os.path.exists(PID_FILE) and open(PID_FILE).read().strip() == str(os.getpid()):
            os.remove(PID_FILE)
    except Exception:
        pass


def handle_signal(signum, _frame):
    _stop["flag"] = True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--daemon", action="store_true", help="常驻运行，持续处理新下载的压缩包")
    ap.add_argument("--once", action="store_true", help="处理当前所有就绪压缩包后退出")
    ap.add_argument("--dry-run", action="store_true", help="只列出待解压压缩包，不解压")
    ap.add_argument("--interval", type=float, default=5.0, help="守护轮询间隔秒，默认5")
    ap.add_argument("--settle", type=float, default=5.0, help="下载完成后静置秒数，默认5")
    ap.add_argument("--keep-archive", action="store_true", help="解压后不删除原压缩包")
    args = ap.parse_args()

    os.makedirs(LOG_DIR, exist_ok=True)
    os.makedirs(TMP_ROOT, exist_ok=True)
    state = load_state()

    if args.dry_run:
        cands = find_ready(args.settle, state)
        log("[extract] 当前就绪压缩包 %d 个" % len(cands))
        for p, st in cands:
            print("  %8.2fMB  %s" % (st.st_size / 1e6, os.path.relpath(p, WORKDIR)))
        return

    lock_fh = acquire_lock()
    if lock_fh is None:
        log("[extract] 已有解压进程在运行，退出")
        return
    write_pid()
    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    try:
        if args.once:
            cands = find_ready(args.settle, state)
            log("[extract] 单次运行，就绪压缩包 %d 个" % len(cands))
            for p, _st in cands:
                if _stop["flag"]:
                    break
                process_archive(p, state, keep_archive=args.keep_archive)
                if args.dry_run:
                    pass
            return

        if args.daemon:
            log("[extract] 解压守护启动 pid=%d interval=%.0fs settle=%.0fs" % (
                os.getpid(), args.interval, args.settle))
            while not _stop["flag"]:
                cands = find_ready(args.settle, state)
                if not cands:
                    time.sleep(max(0.5, args.interval))
                    continue
                for p, _st in cands:
                    if _stop["flag"]:
                        break
                    # 解压前再确认一次仍存在，避免列表过期
                    if not os.path.exists(p):
                        continue
                    process_archive(p, state, keep_archive=args.keep_archive)
            log("[extract] 解压守护停止")
            return

        ap.print_help()
    finally:
        remove_pid()
        try:
            lock_fh.close()
        except Exception:
            pass


if __name__ == "__main__":
    main()
