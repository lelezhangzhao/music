#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""阶段2：逐个调用 getUrl 接口获取网盘链接（限速、可断点续跑）。"""
import concurrent.futures
import json
import os
import sys
import threading
import time

import requests

BASE = "https://www.52ape.com"
HEADERS = {
    "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
    "Accept-Language": "zh-CN,zh;q=0.9",
}
PROGRESS = "/tmp/52ape_links.jsonl"
META = "/tmp/52ape_meta.jsonl"
SITEMAP_IDS = "/tmp/52ape_sitemap_ids.txt"
LOCK = threading.Lock()
GAP = 0.15
COOLDOWN_UNTIL = 0.0
STATS = {"ok": 0, "fail": 0, "retry": 0}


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


def load_ids():
    ids = set()
    cats = {}
    if os.path.exists(META):
        with open(META, encoding="utf-8") as f:
            for line in f:
                try:
                    r = json.loads(line)
                    ids.add(r["id"])
                    cats[r["id"]] = r.get("分类", "")
                except Exception:
                    pass
    if os.path.exists(SITEMAP_IDS):
        with open(SITEMAP_IDS, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    ids.add(line)
    # 优先抓取「无损专区」，其次按 ID 从新到旧
    return sorted(ids, key=lambda x: (0 if cats.get(x) == "无损专区" else 1, -int(x)))


def load_progress():
    done = {}
    if os.path.exists(PROGRESS):
        with open(PROGRESS, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                    done[rec["id"]] = rec
                except Exception:
                    pass
    return done


def fetch_link(session, item_id):
    page_url = f"{BASE}/d/{item_id}.html"
    for attempt in range(8):
        with LOCK:
            wait = COOLDOWN_UNTIL - time.time()
        if wait > 0:
            time.sleep(wait)
        try:
            r = session.get(f"{BASE}/api/search/getUrl", params={"id": item_id}, timeout=20,
                            headers={"Referer": page_url, "X-Requested-With": "XMLHttpRequest"})
            if r.status_code == 200:
                j = r.json()
                if j.get("code") == 200 and isinstance(j.get("data"), dict):
                    d = j["data"]
                    return {"id": item_id, "url": d.get("url") or "", "code": d.get("code") or "",
                            "is_type": d.get("is_type"), "status": "成功", "error": ""}
                return {"id": item_id, "url": "", "code": "", "is_type": None,
                        "status": "接口返回异常", "error": f"{j.get('code')}:{j.get('message', '')}"}
            if r.status_code == 429:
                with LOCK:
                    STATS["retry"] += 1
                time.sleep(1.2 + attempt * 0.8)
                continue
            time.sleep(1.0 + attempt)
        except Exception as e:
            time.sleep(1.0 + attempt * 0.5)
            last = f"{type(e).__name__}"
    return {"id": item_id, "url": "", "code": "", "is_type": None,
            "status": "失败", "error": "max_retry"}


def main():
    workers = int(sys.argv[1]) if len(sys.argv) > 1 else 2
    ids = load_ids()
    done = load_progress()
    done_ids = {k for k, v in done.items() if v.get("status") == "成功"}
    todo = [i for i in ids if i not in done_ids]
    print(f"总 ID {len(ids)}，已成功 {len(done_ids)}，待抓取 {len(todo)}", flush=True)
    if not todo:
        return

    local = threading.local()
    t0 = time.time()
    counter = [0]

    def worker(shard):
        if not hasattr(local, "s"):
            local.s = requests.Session()
            local.s.headers.update(HEADERS)
        for i in shard:
            res = fetch_link(local.s, i)
            with LOCK:
                with open(PROGRESS, "a", encoding="utf-8") as f:
                    f.write(json.dumps(res, ensure_ascii=False) + "\n")
                if res["status"] == "成功":
                    STATS["ok"] += 1
                else:
                    STATS["fail"] += 1
                counter[0] += 1
                if counter[0] % 200 == 0:
                    el = time.time() - t0
                    rate = counter[0] / el
                    eta = (len(todo) - counter[0]) / rate if rate else 0
                    print(f"进度 {counter[0]}/{len(todo)} 成功:{STATS['ok']} 失败:{STATS['fail']} "
                          f"429重试:{STATS['retry']} 速率:{rate:.1f}/s 预计剩余:{eta/3600:.1f}h", flush=True)
            time.sleep(GAP)

    shards = [todo[k::workers] for k in range(workers)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        list(ex.map(worker, shards))
    print(f"完成 成功:{STATS['ok']} 失败:{STATS['fail']} 用时:{(time.time()-t0)/3600:.2f}h", flush=True)


if __name__ == "__main__":
    main()
