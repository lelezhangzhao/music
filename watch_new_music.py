#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""后台持续运行：每小时全量扫描 52ape.com 分类列表，发现新音乐后更新 Excel 并下载。

日志：
  logs/watch.log                     运行/扫描日志
  logs/daily/YYYY-MM-DD.log          每天新增/更新的音乐清单
  logs/new_music_download.log        新音乐下载子进程输出
状态：
  new_music_watch_state.json         待重试链接/下载队列等
"""
import argparse
import concurrent.futures
import fcntl
import html
import json
import math
import os
import re
import select
import signal
import subprocess
import sys
import threading
import time
import traceback
import xml.etree.ElementTree as ET
import zipfile

import requests

import make_excel

WORKDIR = os.path.dirname(os.path.abspath(__file__))
EXCEL = os.path.join(WORKDIR, "52ape全部音乐列表.xlsx")
DOWNLOAD_STATE = os.path.join(WORKDIR, "download_state.jsonl")
DOWNLOADER = os.path.join(WORKDIR, "quark_download_all.py")
STATE_FILE = os.path.join(WORKDIR, "new_music_watch_state.json")
LOG_DIR = os.path.join(WORKDIR, "logs")
DAILY_DIR = os.path.join(LOG_DIR, "daily")
WATCH_LOG = os.path.join(LOG_DIR, "watch.log")
DOWNLOAD_LOG = os.path.join(LOG_DIR, "new_music_download.log")
LOCK_FILE = os.path.join(LOG_DIR, "watch.lock")
PID_FILE = os.path.join(WORKDIR, "new_music_watcher.pid")
DOWNLOAD_PROGRESS = os.path.join(LOG_DIR, "new_music_download_progress.json")

BASE = "https://www.52ape.com"
CATS = ["6", "7", "8", "9", "10", "11", "12", "13", "14", "16"]
HEADERS = {
    "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
    "Accept-Language": "zh-CN,zh;q=0.9",
}
NS = {"m": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}

_log_lock = threading.Lock()


def log(msg):
    line = "[%s] %s" % (time.strftime("%F %T"), msg)
    try:
        print(line, flush=True)
    except Exception:
        pass
    try:
        with _log_lock:
            os.makedirs(LOG_DIR, exist_ok=True)
            with open(WATCH_LOG, "a", encoding="utf-8") as f:
                f.write(line + "\n")
    except Exception:
        pass


def make_session():
    s = requests.Session()
    s.headers.update(HEADERS)
    return s


def clean(text):
    text = re.sub(r"<[^>]+>", " ", text)
    text = html.unescape(text)
    return re.sub(r"\s+", " ", text).strip()


def netdisk_name(url):
    host = url.split("/")[2] if url and "://" in url else ""
    mapping = {
        "pan.quark.cn": "夸克网盘",
        "pan.baidu.com": "百度网盘",
        "www.aliyundrive.com": "阿里云盘",
        "www.alipan.com": "阿里云盘",
        "pan.xunlei.com": "迅雷云盘",
        "cloud.189.cn": "天翼云盘",
        "caiyun.139.com": "移动云盘",
        "www.123pan.com": "123云盘",
        "123pan.com": "123云盘",
        "pan.uc.cn": "UC网盘",
        "drive.uc.cn": "UC网盘",
        "115.com": "115网盘",
    }
    return mapping.get(host, host)


def fetch_page(session, url, retries=4):
    for attempt in range(retries):
        try:
            r = session.get(url, timeout=25)
            if r.status_code == 200:
                return r.text
            if r.status_code == 429:
                time.sleep(2.0 + attempt * 2.0)
                continue
            time.sleep(1.0 + attempt)
        except Exception:
            time.sleep(1.5 * (attempt + 1))
    return None


def parse_cards(text, category):
    out = []
    chunks = re.split(r'<div class="mt-row-card">', text)[1:]
    for chunk in chunks:
        m = re.search(r'<a href="/d/(\d+)\.html" class="row-title">(.*?)</a>', chunk, re.S)
        if not m:
            continue
        rid, title = m.group(1), clean(m.group(2))

        def tag(cls):
            mm = re.search(r'<span class="tag %s">(.*?)</span>' % cls, chunk, re.S)
            return clean(mm.group(1)) if mm else ""

        singer = tag("s").lstrip("🎤").strip()
        fmt = tag("f")
        lang = tag("v")
        mm = re.search(r'<span class="source">(.*?)</span>', chunk, re.S)
        netdisk = clean(mm.group(1)) if mm else ""
        mm = re.search(r'<span class="date">(.*?)</span>', chunk, re.S)
        date = clean(mm.group(1)) if mm else ""
        out.append({"id": rid, "标题": title, "歌手": singer, "格式": fmt, "语种": lang,
                    "分类": category, "网盘": netdisk, "更新时间": date})
    return out


def scan_site(workers):
    """全量扫描所有分类的全部列表页，返回 ({id: card}, 统计信息)"""
    session = make_session()
    tasks = []
    cat_info = []
    for cat in CATS:
        url = "%s/c/%s.html" % (BASE, cat)
        text = fetch_page(session, url)
        if not text:
            log("[scan] 分类 %s 首页获取失败" % cat)
            cat_info.append({"cat": cat, "name": "?", "total": 0, "pages": 0, "ok": False})
            continue
        m = re.search(r'<h1 class="categoryTitle">(.*?)<span class="total">共\s*(\d+)\s*首', text, re.S)
        if not m:
            log("[scan] 分类 %s 无法解析总数" % cat)
            cat_info.append({"cat": cat, "name": "?", "total": 0, "pages": 0, "ok": False})
            continue
        name = clean(m.group(1))
        total = int(m.group(2))
        pages = max(1, math.ceil(total / 20))
        cat_info.append({"cat": cat, "name": name, "total": total, "pages": pages, "ok": True})
        for p in range(1, pages + 1):
            tasks.append((cat, name, p, text if p == 1 else None))

    if not tasks:
        raise RuntimeError("全部分类首页获取失败，无法扫描")

    log("[scan] 开始全量扫描: %d 个分类, 共 %d 页 (并发 %d)" % (len(cat_info), len(tasks), workers))
    meta = {}
    lock = threading.Lock()
    done = [0]
    ok_pages = [0]
    failed = []
    tlocal = threading.local()
    t0 = time.time()

    def work(task):
        try:
            cat, name, p, pre = task
            url = "%s/c/%s.html" % (BASE, cat) if p == 1 else "%s/c/%s-%d.html" % (BASE, cat, p)
            if pre is not None:
                text = pre
            else:
                if not hasattr(tlocal, "s"):
                    tlocal.s = make_session()
                text = fetch_page(tlocal.s, url)
            cards = parse_cards(text, name) if text else []
            return task, text is not None, cards
        except Exception:
            return task, False, []

    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [ex.submit(work, t) for t in tasks]
        for fut in concurrent.futures.as_completed(futs):
            task, page_ok, cards = fut.result()
            with lock:
                done[0] += 1
                if page_ok and isinstance(task, tuple):
                    ok_pages[0] += 1
                    for rec in cards:
                        meta.setdefault(rec["id"], rec)
                elif isinstance(task, tuple):
                    failed.append(task)
                if done[0] % 500 == 0 or done[0] == len(tasks):
                    el = time.time() - t0
                    log("[scan] 进度 %d/%d 页, 成功 %d, 失败 %d, 累计唯一资源 %d, 用时 %.0fs" % (
                        done[0], len(tasks), ok_pages[0], len(failed), len(meta), el))

    if failed:
        log("[scan] 重试失败页 %d 页" % len(failed))
        still = []
        s = make_session()
        for task in failed:
            cat, name, p, _ = task
            url = "%s/c/%s-%d.html" % (BASE, cat, p)
            text = fetch_page(s, url)
            if text:
                ok_pages[0] += 1
                for rec in parse_cards(text, name):
                    meta.setdefault(rec["id"], rec)
            else:
                still.append(task)
        failed = still

    total_expected = sum(c["total"] for c in cat_info)
    stats = {
        "pages": len(tasks),
        "pages_ok": ok_pages[0],
        "pages_failed": len(failed),
        "unique": len(meta),
        "categories_total": total_expected,
        "categories": cat_info,
    }
    log("[scan] 全量扫描完成: %d/%d 页成功, 失败 %d 页, 唯一资源 %d (站点各分类总数合计 %d), 用时 %.1fs" % (
        ok_pages[0], len(tasks), len(failed), len(meta), total_expected, time.time() - t0))
    return meta, stats


def load_excel_rows():
    """读取现有 Excel，返回 {id: 12列数据}"""
    if not os.path.exists(EXCEL):
        return {}
    z = zipfile.ZipFile(EXCEL)
    try:
        xml_bytes = z.read("xl/worksheets/sheet1.xml")
    finally:
        z.close()
    root = ET.fromstring(xml_bytes)
    ncols = len(make_excel.COLS)
    rows = {}
    for row in root.findall(".//m:sheetData/m:row", NS):
        vals = [""] * ncols
        for c in row.findall("m:c", NS):
            ref = c.get("r") or ""
            mm = re.match(r"([A-Z]+)", ref)
            if not mm:
                continue
            idx = 0
            for ch in mm.group(1):
                idx = idx * 26 + (ord(ch) - 64)
            idx -= 1
            if idx < 0 or idx >= ncols:
                continue
            t = c.find(".//m:t", NS)
            if t is not None:
                vals[idx] = t.text or ""
            else:
                v = c.find("m:v", NS)
                vals[idx] = v.text if v is not None and v.text else ""
        rid = str(vals[0]).strip()
        if not rid or rid == "ID":
            continue
        rows[rid] = vals
    return rows


def build_excel_row(card, link):
    rid = str(card.get("id"))
    url = (link or {}).get("url") or ""
    status = (link or {}).get("status") or "未获取"
    ext_code = (link or {}).get("code") or ""
    if status == "成功" and url and not ext_code:
        ext_code = "无"
    netdisk = card.get("网盘") or netdisk_name(url)
    return [
        rid,
        card.get("标题", ""),
        card.get("歌手", ""),
        card.get("格式", ""),
        card.get("语种", ""),
        (card.get("分类") or "").strip(),
        card.get("更新时间", ""),
        netdisk,
        url,
        ext_code,
        "%s/d/%s.html" % (BASE, rid),
        status,
    ]


def write_excel(rows):
    # 写回前剔除已失效(gone)记录，避免与下载器的实时清理相互覆盖导致失效行复活
    dst = load_download_state()
    gone = {rid for rid, rec in dst.items() if rec.get("status") == "gone"}
    if gone:
        rows = {rid: r for rid, r in rows.items() if str(rid) not in gone}
    ordered = sorted(rows.values(), key=lambda r: int(r[0]) if str(r[0]).isdigit() else 0, reverse=True)
    tmp = EXCEL + ".tmp"
    with make_excel.excel_lock():
        make_excel.write_xlsx(ordered, tmp)
        os.replace(tmp, EXCEL)


def fetch_link(session, rid, retries=8):
    page_url = "%s/d/%s.html" % (BASE, rid)
    last = ""
    for attempt in range(retries):
        try:
            r = session.get(
                "%s/api/search/getUrl" % BASE,
                params={"id": rid},
                timeout=20,
                headers={"Referer": page_url, "X-Requested-With": "XMLHttpRequest"},
            )
            if r.status_code == 200:
                j = r.json()
                if j.get("code") == 200 and isinstance(j.get("data"), dict):
                    d = j["data"]
                    return {"id": rid, "url": d.get("url") or "", "code": d.get("code") or "",
                            "is_type": d.get("is_type"), "status": "成功", "error": ""}
                return {"id": rid, "url": "", "code": "", "is_type": None,
                        "status": "接口返回异常", "error": "%s:%s" % (j.get("code"), j.get("message", ""))}
            if r.status_code == 429:
                time.sleep(1.5 + attempt * 0.8)
                continue
            last = "http_%s" % r.status_code
            time.sleep(1.0 + attempt * 0.5)
        except Exception as e:
            last = type(e).__name__
            time.sleep(1.0 + attempt * 0.5)
    return {"id": rid, "url": "", "code": "", "is_type": None,
            "status": "失败", "error": last or "max_retry"}


def fetch_links_batch(cards):
    s = make_session()
    out = {}
    ordered = sorted(cards, key=lambda c: int(c["id"]), reverse=True)
    for i, card in enumerate(ordered):
        rid = str(card["id"])
        out[rid] = fetch_link(s, rid)
        if i + 1 < len(ordered):
            time.sleep(0.18)
    return out


def info_from_card(card, link):
    rid = str(card.get("id"))
    return {
        "id": rid,
        "title": card.get("标题", ""),
        "singer": card.get("歌手", ""),
        "format": card.get("格式", ""),
        "category": (card.get("分类") or "").strip(),
        "site_updated": card.get("更新时间", ""),
        "url": (link or {}).get("url") or "",
        "detail_url": "%s/d/%s.html" % (BASE, rid),
        "found_at": time.strftime("%F %T"),
        "cycles": 0,
    }


def load_download_state():
    state = {}
    if os.path.exists(DOWNLOAD_STATE):
        with open(DOWNLOAD_STATE, encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                    state[str(rec["id"])] = rec
                except Exception:
                    pass
    return state


def load_watch_state():
    if os.path.exists(STATE_FILE):
        try:
            with open(STATE_FILE, encoding="utf-8") as f:
                st = json.load(f)
            if isinstance(st, dict):
                st.setdefault("link_pending", {})
                st.setdefault("download_pending", {})
                return st
        except Exception:
            pass
    return {"started_at": time.strftime("%F %T"), "total_new_found": 0,
            "link_pending": {}, "download_pending": {}}


def save_watch_state(state):
    tmp = STATE_FILE + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f, ensure_ascii=False, indent=1)
        os.replace(tmp, STATE_FILE)
        return True
    except OSError as e:
        # 磁盘满等写失败时保留旧状态文件，并清掉可能残留的半截 tmp
        try:
            os.remove(tmp)
        except OSError:
            pass
        log("保存状态文件失败: %s" % e)
        return False


def append_daily_log(date_str, action, info, status_text):
    os.makedirs(DAILY_DIR, exist_ok=True)
    path = os.path.join(DAILY_DIR, date_str + ".log")
    line = ("[%s] %s | ID=%s | 标题=%s | 歌手=%s | 格式=%s | 分类=%s | 站点更新=%s | 链接=%s | 下载=%s" % (
        time.strftime("%F %T"), action, info.get("id", ""), info.get("title", ""),
        info.get("singer", ""), info.get("format", ""), info.get("category", ""),
        info.get("site_updated", ""), info.get("url", "") or "-", status_text))
    with open(path, "a", encoding="utf-8") as f:
        f.write(line + "\n")


def describe_download_rec(rec):
    if not rec:
        return "未产生下载记录"
    status = rec.get("status")
    if status == "done":
        files = rec.get("files") or []
        return "成功(文件%d个, %.1fMB)" % (len(files), (rec.get("bytes") or 0) / 1e6)
    if status == "gone":
        return "失败(分享失效或为空: %s)" % rec.get("error", "")
    if status == "failed":
        return "失败(%s)" % rec.get("error", "")
    return str(status)


def run_downloader(ids, workers, on_ok=None):
    cmd = [
        sys.executable, "-u", DOWNLOADER,
        "--workers", str(workers),
        "--ids", ",".join(ids),
        "--mode", "direct",
        "--retry-failed",
        "--progress-file", DOWNLOAD_PROGRESS,
        "--log-file", DOWNLOAD_LOG,
    ]
    log("[download] 开始下载 %d 条新音乐/待重试音乐 (workers=%d)" % (len(ids), workers))
    os.makedirs(LOG_DIR, exist_ok=True)
    ok_re = re.compile(r"\[w\d+\] OK id=(\d+) files=(\d+) bytes=(\d+)")
    retry_re = re.compile(r"\[w\d+\] id=(\d+) 第(\d+)次失败: (.*)")
    gone_re = re.compile(r"\[w\d+\] 失效 id=(\d+) (.*)")
    ts_re = re.compile(r"^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\] ")
    live_done = set()
    ok_logged = set()
    ok_count = [0]
    total = len(ids)
    rc = None
    try:
        with open(DOWNLOAD_LOG, "a", encoding="utf-8") as out:
            out.write("\n[%s] ===== 新音乐下载开始 ids=%s =====\n" % (time.strftime("%F %T"), ",".join(ids)))
            out.flush()
            p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
            deadline = time.time() + 7200
            try:
                while True:
                    if time.time() > deadline:
                        p.kill()
                        rc = 124
                        log("[download] 下载子进程超时(2小时)")
                        break
                    rlist, _, _ = select.select([p.stdout], [], [], 1.0)
                    if not rlist:
                        if p.poll() is not None:
                            break
                        continue
                    line = p.stdout.readline()
                    if not line:
                        break
                    s = line.strip()
                    if not ts_re.match(s):
                        # 子进程自己的 log() 已直接写入 DOWNLOAD_LOG；仅补充非日志行（如 traceback）
                        out.write(line)
                        out.flush()
                    m = ok_re.search(s)
                    if m:
                        rid, files, nbytes = m.group(1), int(m.group(2)), int(m.group(3))
                        live_done.add(rid)
                        if rid not in ok_logged:
                            ok_logged.add(rid)
                            ok_count[0] += 1
                            log("[download] 已完成 id=%s 文件=%d 大小=%.1fMB 本轮成功 %d/%d" % (
                                rid, files, nbytes / 1e6, ok_count[0], total))
                            if on_ok:
                                try:
                                    on_ok(rid, files, nbytes)
                                except Exception as e:
                                    log("[log] 写每日日志失败: %s" % e)
                        continue
                    m = retry_re.search(s)
                    if m:
                        log("[download] 失败重试 id=%s 第%s次: %s" % (
                            m.group(1), m.group(2), m.group(3)[:180]))
                        continue
                    m = gone_re.search(s)
                    if m:
                        log("[download] 失效 id=%s %s" % (m.group(1), m.group(2)[:180]))
                        continue
                if rc is None:
                    rc = p.wait()
                else:
                    p.wait()
            finally:
                try:
                    p.stdout.close()
                except Exception:
                    pass
                if p.poll() is None:
                    try:
                        p.kill()
                    except Exception:
                        pass
            out.write("[%s] ===== 新音乐下载结束 rc=%s =====\n" % (time.strftime("%F %T"), rc))
    except Exception as e:
        log("[download] 启动下载子进程失败: %s" % e)
        return 1, live_done
    log("[download] 子进程结束 rc=%s" % rc)
    return rc, live_done


def run_cycle(args, wstate):
    t0 = time.time()
    today = time.strftime("%Y-%m-%d")

    scan_meta, scan_stats = scan_site(args.scan_workers)
    rows = load_excel_rows()
    dst = load_download_state()
    gone_ids = {rid for rid, rec in dst.items() if rec.get("status") == "gone"}
    pruned = [rid for rid in rows.keys() if rid in gone_ids]
    for rid in pruned:
        del rows[rid]
    if pruned:
        write_excel(rows)
        log("[cleanup] 从 Excel 移除 %d 条失效(gone)记录，剩余 %d 条" % (len(pruned), len(rows)))
    known = set(rows.keys())
    log("[scan] Excel 现有 %d 条记录" % len(rows))

    new_cards = [card for rid, card in scan_meta.items()
                 if str(rid) not in known and str(rid) not in gone_ids]
    new_cards.sort(key=lambda c: int(c["id"]), reverse=True)
    new_ids_found = set(str(c["id"]) for c in new_cards)

    link_pending = wstate.setdefault("link_pending", {})
    pending = wstate.setdefault("download_pending", {})
    events = []                 # (action, info, status_text) 写入当天日志
    log_action = {}             # rid -> 当天日志动作（本次新发现/补获链接）
    excel_dirty = False

    if new_cards:
        log("[new] 发现 %d 首新音乐，开始获取网盘链接" % len(new_cards))
        links = fetch_links_batch(new_cards)
        for card in new_cards:
            rid = str(card["id"])
            link = links.get(rid) or {}
            rows[rid] = build_excel_row(card, link)
            excel_dirty = True
            info = info_from_card(card, link)
            url = info["url"]
            if link.get("status") == "成功" and url.startswith("https://pan.quark.cn/s/"):
                pending[rid] = info
                log_action[rid] = "新增"
            elif link.get("status") == "成功" and url:
                events.append(("新增", info, "跳过下载(非夸克网盘: %s)" % netdisk_name(url)))
            else:
                link_pending[rid] = {"card": card, "info": info, "since": time.strftime("%F %T"),
                                     "last_error": link.get("error") or link.get("status") or ""}
                events.append(("新增", info, "链接获取失败(%s)，将自动重试" % (link.get("error") or link.get("status"))))
            log("[new] ID=%s %s - %s | %s | 分类=%s | 链接=%s" % (
                rid, info["title"], info["singer"], info["format"], info["category"],
                link.get("status")))
        if excel_dirty:
            write_excel(rows)
            excel_dirty = False
            log("[excel] 已更新 %s，共 %d 条" % (EXCEL, len(rows)))
    else:
        log("[new] 本次全量扫描未发现新音乐")

    # 重试历史获取链接失败的条目（不包含本轮刚失败的新条目）
    retry_link_ids = [rid for rid in list(link_pending.keys()) if rid not in new_ids_found]
    if retry_link_ids:
        log("[link] 重试获取 %d 条历史失败的新音乐链接" % len(retry_link_ids))
        s = make_session()
        for i, rid in enumerate(retry_link_ids):
            lp = link_pending.get(rid)
            if not lp:
                continue
            card = lp.get("card") or {}
            link = fetch_link(s, rid)
            if i + 1 < len(retry_link_ids):
                time.sleep(0.18)
            if link.get("status") == "成功" and link.get("url"):
                rows[rid] = build_excel_row(card, link)
                excel_dirty = True
                info = info_from_card(card, link)
                info["found_at"] = (lp.get("info") or {}).get("found_at") or info["found_at"]
                del link_pending[rid]
                url = info["url"]
                if url.startswith("https://pan.quark.cn/s/"):
                    pending[rid] = info
                    log_action[rid] = "新增(补获链接)"
                else:
                    events.append(("新增(补获链接)", info, "跳过下载(非夸克网盘: %s)" % netdisk_name(url)))
                log("[link] ID=%s 链接获取成功 %s" % (rid, url))
            else:
                lp["last_error"] = link.get("error") or link.get("status") or ""
                log("[link] ID=%s 链接仍获取失败: %s" % (rid, lp["last_error"]))
        if excel_dirty:
            write_excel(rows)
            excel_dirty = False
            log("[excel] 补齐链接后已更新 %s，共 %d 条" % (EXCEL, len(rows)))

    # 在启动下载/写日志前先落盘待重试队列，避免进程中途退出丢失新条目
    wstate["link_pending"] = link_pending
    wstate["download_pending"] = pending
    save_watch_state(wstate)

    # 先处理 pending 中其实已经在 download_state 里完成/失效的记录
    dst = load_download_state()
    for rid in list(pending.keys()):
        rec = dst.get(rid)
        if rec and rec.get("status") in ("done", "gone"):
            info = pending.pop(rid)
            txt = describe_download_rec(rec)
            if rid in log_action:
                events.append((log_action[rid], info, txt))
            elif rec.get("status") == "done":
                events.append(("补下载成功", info, txt))
            else:
                events.append(("下载失败", info, txt))
            log("[download] ID=%s 状态已存在: %s" % (rid, txt))

    # 下载新音乐及待重试队列
    attempted_ids = [rid for rid in pending.keys()]
    live_done_logged = set()
    if attempted_ids:
        def on_download_ok(rid, files, nbytes):
            info = pending.get(rid)
            if not info or rid in live_done_logged:
                return
            action = log_action.get(rid) or "补下载成功"
            status_text = "成功(文件%d个, %.1fMB)" % (files, nbytes / 1e6)
            append_daily_log(today, action, info, status_text)
            live_done_logged.add(rid)

        rc, live_done = run_downloader(attempted_ids, args.download_workers, on_ok=on_download_ok)
        dst = load_download_state()
        for rid in attempted_ids:
            info = pending.get(rid)
            if not info:
                continue
            rec = dst.get(rid)
            status = rec.get("status") if rec else ""
            if status == "done":
                del pending[rid]
                txt = describe_download_rec(rec)
                if rid in live_done_logged:
                    continue
                if rid in log_action:
                    events.append((log_action[rid], info, txt))
                else:
                    events.append(("补下载成功", info, txt))
                log("[download] ID=%s 下载成功: %s" % (rid, txt))
            elif status == "gone":
                del pending[rid]
                txt = describe_download_rec(rec)
                if rid in log_action:
                    events.append((log_action[rid], info, txt))
                else:
                    events.append(("下载失败", info, txt))
                log("[download] ID=%s 下载失败: %s" % (rid, txt))
            elif rec and rec.get("status") == "failed" and int(rec.get("attempts") or 0) >= 3:
                del pending[rid]
                final_txt = "失败(停止重试: %s)" % (rec.get("error") or "failed")
                if rid in log_action:
                    events.append((log_action[rid], info, final_txt))
                else:
                    events.append(("下载失败(停止重试)", info, final_txt))
                log("[download] ID=%s 停止重试: %s" % (rid, final_txt))
            else:
                txt = describe_download_rec(rec) if rec else "未完成(未生成下载记录)"
                if rc == 3:
                    # 登录态失效：保留队列，不消耗重试次数
                    if rid in log_action:
                        events.append((log_action[rid], info, txt + "，登录态恢复后将自动重试"))
                    log("[download] ID=%s 未完成(登录态可能失效): %s" % (rid, txt))
                else:
                    cycles = int(info.get("cycles") or 0) + 1
                    info["cycles"] = cycles
                    if cycles >= args.max_cycles:
                        del pending[rid]
                        final_txt = "失败(已达重试上限%d次: %s)" % (
                            cycles, rec.get("error") if rec else "unknown")
                        if rid in log_action:
                            events.append((log_action[rid], info, final_txt))
                        else:
                            events.append(("下载失败(停止重试)", info, final_txt))
                        log("[download] ID=%s 放弃重试: %s" % (rid, final_txt))
                    else:
                        if rid in log_action:
                            events.append((log_action[rid], info, txt + "，将自动重试"))
                        log("[download] ID=%s 第%d轮下载失败，稍后重试: %s" % (rid, cycles, txt))
    elif new_cards or retry_link_ids:
        log("[download] 本轮没有需要下载的夸克链接")

    # 写入每天日志
    for action, info, status_text in events:
        try:
            append_daily_log(today, action, info, status_text)
        except Exception as e:
            log("[log] 写每日日志失败: %s" % e)

    wstate["last_scan_at"] = time.strftime("%F %T")
    wstate["last_scan"] = scan_stats
    wstate["total_new_found"] = int(wstate.get("total_new_found") or 0) + len(new_cards)
    wstate["last_cycle_new"] = len(new_cards)
    wstate["last_cycle_at"] = time.strftime("%F %T")
    wstate["link_pending"] = link_pending
    wstate["download_pending"] = pending
    save_watch_state(wstate)

    log("[cycle] 完成: 本次新增=%d, 链接待重试=%d, 下载待重试=%d, 每日日志条目=%d, 用时=%.1fs" % (
        len(new_cards), len(link_pending), len(pending), len(events) + len(live_done_logged), time.time() - t0))


def main():
    ap = argparse.ArgumentParser(description="每小时全量扫描 52ape.com 新音乐并更新 Excel/下载/记录日志")
    ap.add_argument("--interval", type=int, default=3600, help="扫描间隔秒数，默认 3600")
    ap.add_argument("--scan-workers", type=int, default=8, help="全量扫描网页并发数，默认 8")
    ap.add_argument("--download-workers", type=int, default=2, help="新音乐下载并发数，默认 2")
    ap.add_argument("--max-cycles", type=int, default=6, help="下载失败最多重试轮数，默认 6")
    ap.add_argument("--once", action="store_true", help="只执行一轮扫描后退出")
    args = ap.parse_args()

    os.makedirs(LOG_DIR, exist_ok=True)
    os.makedirs(DAILY_DIR, exist_ok=True)

    lock_f = open(LOCK_FILE, "a+")
    try:
        fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("已有新音乐扫描进程在运行，退出。", file=sys.stderr)
        return 1
    with open(PID_FILE, "w", encoding="utf-8") as f:
        f.write(str(os.getpid()))

    def handle_sig(signum, frame):
        raise KeyboardInterrupt()

    signal.signal(signal.SIGTERM, handle_sig)
    signal.signal(signal.SIGINT, handle_sig)

    log("启动新音乐监控: interval=%ds scan_workers=%d download_workers=%d mode=%s" % (
        args.interval, args.scan_workers, args.download_workers, "once" if args.once else "daemon"))
    wstate = load_watch_state()
    try:
        while True:
            cycle_start = time.time()
            try:
                run_cycle(args, wstate)
            except Exception:
                log("周期执行异常:\n%s" % traceback.format_exc())
            if args.once:
                break
            elapsed = time.time() - cycle_start
            wait = max(30.0, args.interval - elapsed)
            next_ts = time.strftime("%F %T", time.localtime(time.time() + wait))
            log("下次全量扫描时间: %s (等待 %.0fs)" % (next_ts, wait))
            time.sleep(wait)
    except KeyboardInterrupt:
        log("收到停止信号，退出")
    finally:
        try:
            os.remove(PID_FILE)
        except Exception:
            pass
        try:
            lock_f.close()
        except Exception:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
