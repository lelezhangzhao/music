#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""检测 dr-remote-ssh 远程下载目录与本地 downloads 中重复的歌曲（保留本地）。

规则：
- 只比较音频文件，忽略 .part 等临时文件；
- 文件名去掉单文件分享的 "<数字>_" 前缀并忽略大小写后按 basename 比较；
- 同名且文件大小一致的视为重复（--apply 时删除远程文件、保留本地）；
- 同名但大小不同默认只报告，加 --delete-same-name 才一并删除远程；
- --watch 定时循环检测（配合 --apply 持续清理远程重复，释放远程空间）。
"""
import argparse
import base64
import fcntl
import json
import os
import re
import shlex
import subprocess
import sys
import time

WORKDIR = os.path.dirname(os.path.abspath(__file__))
DEFAULT_LOCAL_DIR = os.path.join(WORKDIR, "downloads")
DEFAULT_REMOTE_DIR = "/home/zhaozhang/music-dl/downloads"
DEFAULT_REMOTE = "dr-remote-ssh"
DEFAULT_KEY = os.path.expanduser("~/.ssh/id_rsa")
LOG_FILE = os.path.join(WORKDIR, "logs", "dedupe_remote.log")
REPORT_FILE = os.path.join(WORKDIR, "logs", "dedupe_remote_report.json")
PID_FILE = os.path.join(WORKDIR, "dedupe_remote.pid")
WATCH_LOCK = "/tmp/dedupe_remote_watch.lock"

AUDIO_EXTS = {
    ".mp3", ".flac", ".wav", ".ape", ".m4a", ".aac", ".ogg", ".wma",
    ".dsf", ".dff", ".dts", ".opus", ".aif", ".aiff", ".alac", ".wv", ".tak", ".mpc",
}
_RID_PREFIX_RE = re.compile(r"^\d+_")

_REMOTE_SCAN = r'''
import json, os, sys
root = sys.argv[1]
exts = set(%r)
for dirpath, _, filenames in os.walk(root):
    for fn in filenames:
        if fn.endswith(".part") or fn.startswith("."):
            continue
        if os.path.splitext(fn)[1].lower() not in exts:
            continue
        p = os.path.join(dirpath, fn)
        try:
            st = os.stat(p)
        except OSError:
            continue
        print(json.dumps({"name": fn, "size": st.st_size, "path": p}, ensure_ascii=False))
'''

_REMOTE_DELETE = r'''
import json, os, sys
root = os.path.realpath(sys.argv[1])
raw = sys.stdin.buffer.read()
paths = [p.decode("utf-8", "surrogateescape") for p in raw.split(b"\0") if p]
deleted = 0
freed = 0
errors = []
for p in paths:
    rp = os.path.realpath(p)
    if not rp.startswith(root + os.sep):
        errors.append("%s: out of root" % p)
        continue
    if rp.endswith(".part"):
        continue
    try:
        st = os.stat(rp)
        os.remove(rp)
        deleted += 1
        freed += st.st_size
    except FileNotFoundError:
        continue
    except Exception as e:
        errors.append("%s: %s" % (p, e))
        continue
    d = os.path.dirname(rp)
    while d and d != root and d.startswith(root + os.sep):
        try:
            os.rmdir(d)
        except OSError:
            break
        d = os.path.dirname(d)
print(json.dumps({"deleted": deleted, "freed": freed, "errors": errors}, ensure_ascii=False))
'''


def log(msg):
    line = "[%s] %s" % (time.strftime("%F %T"), msg)
    print(line, flush=True)
    try:
        os.makedirs(os.path.dirname(LOG_FILE), exist_ok=True)
        with open(LOG_FILE, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except Exception:
        pass


def audio_key(filename):
    """归一化歌曲文件名：去掉 <分享id>_ 前缀并转小写。"""
    return _RID_PREFIX_RE.sub("", filename, count=1).lower()


def _ssh_base(args):
    return [
        "ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
        "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
        "-i", os.path.expanduser(args.ssh_key), args.remote,
    ]


def _run_remote_script(args, script, stdin_bytes=None, timeout=300):
    b64 = base64.b64encode(script.encode("utf-8")).decode("ascii")
    # 用 -c 执行脚本，保持 stdin 留给数据（删除文件列表）
    remote_cmd = "python3 -c 'import base64; exec(base64.b64decode(\"%s\"))' %s" % (
        b64, shlex.quote(args.remote_dir))
    cmd = _ssh_base(args) + [remote_cmd]
    return subprocess.run(cmd, input=stdin_bytes, capture_output=True, timeout=timeout)


def scan_remote(args):
    script = _REMOTE_SCAN % sorted(AUDIO_EXTS)
    r = _run_remote_script(args, script)
    if r.returncode != 0:
        raise RuntimeError("远程扫描失败: %s" % (r.stderr.decode("utf-8", "ignore").strip()[:300] or r.returncode))
    files = []
    for line in r.stdout.decode("utf-8", "ignore").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            files.append(json.loads(line))
        except Exception:
            pass
    return files


def delete_remote(args, paths):
    script = _REMOTE_DELETE
    data = b"\0".join(p.encode("utf-8") for p in paths)
    r = _run_remote_script(args, script, stdin_bytes=data)
    if r.returncode != 0:
        raise RuntimeError("远程删除失败: %s" % (r.stderr.decode("utf-8", "ignore").strip()[:300] or r.returncode))
    out = r.stdout.decode("utf-8", "ignore").strip().splitlines()
    if not out:
        return {"deleted": 0, "freed": 0, "errors": ["empty output"]}
    return json.loads(out[-1])


def scan_local(local_dir):
    index = {}
    count = 0
    for dirpath, _, filenames in os.walk(local_dir):
        for fn in filenames:
            if fn.endswith(".part") or fn.startswith("."):
                continue
            if os.path.splitext(fn)[1].lower() not in AUDIO_EXTS:
                continue
            p = os.path.join(dirpath, fn)
            try:
                size = os.path.getsize(p)
            except OSError:
                continue
            index.setdefault(audio_key(fn), {})[size] = os.path.relpath(p, WORKDIR)
            count += 1
    return index, count


def save_report(report):
    try:
        os.makedirs(os.path.dirname(REPORT_FILE), exist_ok=True)
        tmp = REPORT_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(report, f, ensure_ascii=False, indent=1)
        os.replace(tmp, REPORT_FILE)
    except Exception as e:
        log("写报告失败: %s" % e)


def run_once(args):
    t0 = time.time()
    local_index, local_count = scan_local(args.local_dir)
    remote_files = scan_remote(args)
    dup_same = []
    dup_diff = []
    for rf in remote_files:
        entry = local_index.get(audio_key(rf["name"]))
        if not entry:
            continue
        if rf["size"] in entry:
            rf["local"] = entry[rf["size"]]
            dup_same.append(rf)
        else:
            rf["local_sizes"] = sorted(entry.keys())
            dup_diff.append(rf)
    dup_bytes = sum(f["size"] for f in dup_same)
    diff_bytes = sum(f["size"] for f in dup_diff)
    log("扫描完成: 本地音频=%d 远程音频=%d 重复(同名同大小)=%d(%.2fGB) 同名不同大小=%d(%.2fGB) 用时=%.1fs" % (
        local_count, len(remote_files), len(dup_same), dup_bytes / 1e9,
        len(dup_diff), diff_bytes / 1e9, time.time() - t0))

    to_delete = list(dup_same)
    if args.delete_same_name:
        to_delete += dup_diff
    report = {
        "time": time.strftime("%F %T"),
        "local_dir": args.local_dir,
        "remote": args.remote,
        "remote_dir": args.remote_dir,
        "local_audio": local_count,
        "remote_audio": len(remote_files),
        "dup_same": len(dup_same),
        "dup_same_bytes": dup_bytes,
        "dup_diff": len(dup_diff),
        "dup_diff_bytes": diff_bytes,
        "apply": bool(args.apply),
        "delete_same_name": bool(args.delete_same_name),
    }
    if args.apply and to_delete:
        res = delete_remote(args, [f["path"] for f in to_delete])
        log("远程删除重复: deleted=%d freed=%.2fGB errors=%d" % (
            res.get("deleted", 0), res.get("freed", 0) / 1e9, len(res.get("errors") or [])))
        report["deleted"] = res.get("deleted", 0)
        report["freed_bytes"] = res.get("freed", 0)
        report["delete_errors"] = res.get("errors") or []
    elif args.apply:
        report["deleted"] = 0
        report["freed_bytes"] = 0

    # 报告里保留样本明细，避免文件无限膨胀
    report["dup_same_samples"] = [
        {"remote": f["path"], "size": f["size"], "local": f.get("local", "")}
        for f in dup_same[:200]
    ]
    report["dup_diff_samples"] = [
        {"remote": f["path"], "size": f["size"], "local_sizes": f.get("local_sizes", [])}
        for f in dup_diff[:200]
    ]
    if dup_same:
        for f in dup_same[:5]:
            log("  重复: 远程=%s (%.2fMB) 本地=%s" % (
                f["path"], f["size"] / 1e6, f.get("local", "")))
    save_report(report)
    return report


def watch(args):
    lockf = open(WATCH_LOCK, "w")
    try:
        fcntl.flock(lockf, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("已有 dedupe_remote.py --watch 在运行", file=sys.stderr)
        sys.exit(1)
    with open(PID_FILE, "w") as f:
        f.write(str(os.getpid()))
    log("启动定时检测: interval=%ds apply=%s delete_same_name=%s remote=%s dir=%s" % (
        max(10, args.interval), args.apply, args.delete_same_name, args.remote, args.remote_dir))
    try:
        while True:
            try:
                run_once(args)
            except Exception as e:
                log("本轮检测失败: %s" % e)
            time.sleep(max(10, args.interval))
    finally:
        try:
            os.remove(PID_FILE)
        except OSError:
            pass


def main():
    ap = argparse.ArgumentParser(description="检测并清理 dr-remote-ssh 远程下载目录与本地重复的歌曲（保留本地）")
    ap.add_argument("--local-dir", default=DEFAULT_LOCAL_DIR)
    ap.add_argument("--remote", default=DEFAULT_REMOTE)
    ap.add_argument("--remote-dir", default=DEFAULT_REMOTE_DIR)
    ap.add_argument("--ssh-key", default=DEFAULT_KEY)
    ap.add_argument("--apply", action="store_true", help="删除远程重复文件（默认只检测报告）")
    ap.add_argument("--delete-same-name", action="store_true", help="同名但大小不同的音频也视为重复并删除远程（默认只报告）")
    ap.add_argument("--watch", action="store_true", help="常驻定时检测")
    ap.add_argument("--interval", type=int, default=600, help="watch 间隔秒数，默认 600")
    args = ap.parse_args()
    if args.watch:
        watch(args)
        return 0
    run_once(args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
