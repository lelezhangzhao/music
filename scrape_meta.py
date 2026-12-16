#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""阶段1：抓取 52ape.com 全部分类列表页，获取所有音乐元数据。"""
import concurrent.futures
import html
import json
import math
import re
import threading
import time

import requests

BASE = "https://www.52ape.com"
HEADERS = {
    "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
    "Accept-Language": "zh-CN,zh;q=0.9",
}
CATS = ["6", "7", "8", "9", "10", "11", "12", "13", "14", "16"]
OUT = "/tmp/52ape_meta.jsonl"
LOCK = threading.Lock()
DONE_PAGES = 0
TOTAL_PAGES = 0


def clean(s):
    s = re.sub(r"<[^>]+>", " ", s)
    s = html.unescape(s)
    return re.sub(r"\s+", " ", s).strip()


def parse_cards(text, category):
    out = []
    chunks = re.split(r'<div class="mt-row-card">', text)[1:]
    for c in chunks:
        m = re.search(r'<a href="/d/(\d+)\.html" class="row-title">(.*?)</a>', c, re.S)
        if not m:
            continue
        rid, title = m.group(1), clean(m.group(2))
        def tag(cls):
            mm = re.search(r'<span class="tag %s">(.*?)</span>' % cls, c, re.S)
            return clean(mm.group(1)) if mm else ""
        singer = tag("s").lstrip("🎤").strip()
        fmt = tag("f")
        lang = tag("v")
        mm = re.search(r'<span class="source">(.*?)</span>', c, re.S)
        netdisk = clean(mm.group(1)) if mm else ""
        mm = re.search(r'<span class="date">(.*?)</span>', c, re.S)
        date = clean(mm.group(1)) if mm else ""
        out.append({"id": rid, "标题": title, "歌手": singer, "格式": fmt, "语种": lang,
                    "分类": category, "网盘": netdisk, "更新时间": date})
    return out


def fetch_page(url, session):
    for attempt in range(5):
        try:
            r = session.get(url, timeout=25)
            if r.status_code == 200:
                return r.text
            if r.status_code == 429:
                time.sleep(2 + attempt * 2)
                continue
            return None
        except Exception:
            time.sleep(1.5 * (attempt + 1))
    return None


def main():
    session = requests.Session()
    session.headers.update(HEADERS)
    # 先拿每个分类的名称和总数
    tasks = []
    for cat in CATS:
        url = f"{BASE}/c/{cat}.html"
        text = fetch_page(url, session)
        if not text:
            print(f"分类 {cat} 首页获取失败", flush=True)
            continue
        m = re.search(r'<h1 class="categoryTitle">(.*?)<span class="total">共\s*(\d+)\s*首', text, re.S)
        if not m:
            print(f"分类 {cat} 无法解析总数", flush=True)
            continue
        name = clean(m.group(1))
        total = int(m.group(2))
        pages = max(1, math.ceil(total / 20))
        print(f"分类 {cat} {name}: {total} 首, {pages} 页", flush=True)
        tasks.append((cat, name, 1, text))
        for p in range(2, pages + 1):
            tasks.append((cat, name, p, None))

    global DONE_PAGES, TOTAL_PAGES
    TOTAL_PAGES = len(tasks)
    meta = {}

    def work(t):
        cat, name, p, pre = t
        url = f"{BASE}/c/{cat}.html" if p == 1 else f"{BASE}/c/{cat}-{p}.html"
        s = requests.Session()
        s.headers.update(HEADERS)
        text = pre if pre is not None else fetch_page(url, s)
        cards = parse_cards(text, name) if text else []
        with LOCK:
            global DONE_PAGES
            DONE_PAGES += 1
            for rec in cards:
                meta[rec["id"]] = rec
            if DONE_PAGES % 200 == 0 or DONE_PAGES == TOTAL_PAGES:
                print(f"分类页进度 {DONE_PAGES}/{TOTAL_PAGES} 累计唯一资源 {len(meta)}", flush=True)
        return cards

    t0 = time.time()
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        list(ex.map(work, tasks))
    print(f"分类页抓取完成，用时 {time.time()-t0:.1f}s，唯一资源 {len(meta)}", flush=True)
    with open(OUT, "w", encoding="utf-8") as f:
        for rec in meta.values():
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
