#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""实时观测 downloads 目录下的 .part 临时文件，定期把下载中进度写入日志。

只读扫描文件大小变化，不修改、不重启主下载进程。
日志：logs/download_live.log
"""
import argparse
import fcntl
import os
import signal
import sys
import time
from datetime import datetime

WORKDIR = os.path.dirname(os.path.abspath(__file__))
DOWNLOAD_DIR = os.path.join(WORKDIR, "downloads")
LOG_DIR = os.path.join(WORKDIR, "logs")
LIVE_LOG = os.path.join(LOG_DIR, "download_live.log")
LOCK_FILE = os.path.join(LOG_DIR, "download_live.lock")
PID_FILE = os.path.join(WORKDIR, "download_live_watcher.pid")

_stop = False


def on_signal(signum, frame):
    global _stop
    _stop = True


def fmt_size(n):
    n = float(n)
    if n >= 1e9:
        return "%.2f GB" % (n / 1e9)
    if n >= 1e6:
        return "%.1f MB" % (n / 1e6)
    if n >= 1e3:
        return "%.1f KB" % (n / 1e3)
    return "%.0f B" % n


def stamp():
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def write_log(text):
    os.makedirs(LOG_DIR, exist_ok=True)
    with open(LIVE_LOG, "a", encoding="utf-8") as f:
        f.write(text)
        f.flush()


def log(msg):
    write_log("[%s] %s\n" % (stamp(), msg))


def snapshot():
    """返回 {绝对路径: (大小, 修改时间)}"""
    res = {}
    if not os.path.isdir(DOWNLOAD_DIR):
        return res
    for root, dirs, files in os.walk(DOWNLOAD_DIR):
        for fn in files:
            if not fn.endswith(".part"):
                continue
            p = os.path.join(root, fn)
            try:
                st = os.stat(p)
            except OSError:
                continue
            res[p] = (st.st_size, st.st_mtime)
    return res


def tag_and_short(p):
    rel = os.path.relpath(p, DOWNLOAD_DIR)
    parts = rel.split(os.sep)
    base = parts[-1]
    if len(parts) > 1 and parts[0].isdigit():
        tag = parts[0]
    elif base.split("_", 1)[0].isdigit():
        tag = base.split("_", 1)[0]
    else:
        tag = "-"
    short = rel if len(rel) <= 70 else rel[:69] + "…"
    return tag, short


def find_main_downloaders():
    """扫描 /proc 找主批量下载进程（不含 --ids 的 quark_download_all.py）"""
    pids = []
    try:
        entries = os.listdir("/proc")
    except OSError:
        return pids
    for e in entries:
        if not e.isdigit():
            continue
        try:
            with open("/proc/%s/cmdline" % e, "rb") as f:
                cmd = f.read().replace(b"\x00", b" ").decode("utf-8", "ignore")
        except OSError:
            continue
        if "quark_download_all.py" in cmd and "--workers" in cmd and "--ids" not in cmd:
            pids.append(e)
    return pids


def build_report(prev, prev_ts):
    cur = snapshot()
    now = time.time()
    elapsed = (now - prev_ts) if prev_ts else 0
    total = sum(size for size, _ in cur.values())

    head = "下载中 %d 个 .part，合计 %s" % (len(cur), fmt_size(total))
    if prev is not None and elapsed > 0:
        growth = 0
        for p, (size, _) in cur.items():
            if p in prev:
                growth += max(0, size - prev[p][0])
        head += "，近 %.0fs 增长 %s（%s/s）" % (elapsed, fmt_size(growth), fmt_size(growth / elapsed))
    else:
        head += "（基线快照）"

    main_pids = find_main_downloaders()
    if main_pids:
        head += " | 主进程 PID=%s 运行中" % ",".join(main_pids)
    else:
        head += " | 未发现主下载进程"

    lines = [head]

    if prev is not None:
        # 已消失的 .part（通常是整包下载完成或失败清理）
        for p in sorted(prev):
            if p not in cur:
                tag, short = tag_and_short(p)
                lines.append("  * 结束/消失 id=%s（上次大小 %s）%s" % (tag, fmt_size(prev[p][0]), short))

    for p, (size, mtime) in sorted(cur.items(), key=lambda kv: -kv[1][0]):
        tag, short = tag_and_short(p)
        age = max(0, now - mtime)
        if prev is not None and p in prev and elapsed > 0:
            delta = max(0, size - prev[p][0])
            spd = delta / elapsed
            detail = "+%s（%s/s）" % (fmt_size(delta), fmt_size(spd))
        elif prev is None:
            detail = "开始观测"
        else:
            detail = "新出现"
        lines.append("  - id=%s %s %s 最后写入%.0fs前 | %s" % (tag, fmt_size(size), detail, age, short))

    return lines, cur, now


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--interval", type=int, default=60, help="刷新间隔秒数（默认60）")
    ap.add_argument("--max-cycles", type=int, default=0, help="最多执行轮数，0=一直运行")
    args = ap.parse_args()

    os.makedirs(LOG_DIR, exist_ok=True)
    lock_f = open(LOCK_FILE, "a+")
    try:
        fcntl.flock(lock_f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("已有另一个监控进程在运行，退出")
        sys.exit(1)

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    with open(PID_FILE, "w") as f:
        f.write(str(os.getpid()))

    log("实时进度监控启动 PID=%d 间隔=%ds 目录=%s" % (os.getpid(), args.interval, DOWNLOAD_DIR))

    prev, prev_ts = None, None
    cycles = 0
    try:
        while not _stop:
            lines, cur, now = build_report(prev, prev_ts)
            rest = ("\n" + "\n".join(lines[1:])) if len(lines) > 1 else ""
            write_log("%s[%s] %s%s\n" % ("\n" if cycles else "", stamp(), lines[0], rest))
            prev, prev_ts = cur, now
            cycles += 1
            if args.max_cycles and cycles >= args.max_cycles:
                break
            slept = 0
            while slept < args.interval and not _stop:
                time.sleep(1)
                slept += 1
    finally:
        try:
            with open(PID_FILE, "w") as f:
                f.write("")
            os.remove(PID_FILE)
        except OSError:
            pass
        log("实时进度监控退出 PID=%d" % os.getpid())
        lock_f.close()


if __name__ == "__main__":
    main()
