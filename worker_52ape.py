#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""通用抓取 worker：读取 ID 列表（每行一个），分批调用 getUrl 接口，结果追加写入 JSONL。
用法: python3 worker_52ape.py <ids_file> <out_file> [workers] [gap]
"""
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
LOCK = threading.Lock()
STATS = {"ok": 0, "fail": 0, "retry": 0}


def load_done_ids(path):
    done = set()
    if os.path.exists(path):
        with open(path, encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    r = json.loads(line)
                    if r.get("status") == "成功":
                        done.add(str(r["id"]))
                except Exception:
                    pass
    return done


def fetch_link(session, item_id):
    page_url = f"{BASE}/d/{item_id}.html"
    last = ""
    for attempt in range(10):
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
                time.sleep(1.0 + attempt * 0.5)
                continue
            last = f"http_{r.status_code}"
            time.sleep(1.0 + attempt * 0.5)
        except Exception as e:
            last = type(e).__name__
            time.sleep(1.0 + attempt * 0.5)
    return {"id": item_id, "url": "", "code": "", "is_type": None,
            "status": "失败", "error": last or "max_retry"}


def main():
    ids_file = sys.argv[1]
    out_file = sys.argv[2]
    workers = int(sys.argv[3]) if len(sys.argv) > 3 else 2
    gap = float(sys.argv[4]) if len(sys.argv) > 4 else 0.15

    with open(ids_file, encoding="utf-8") as f:
        ids = [x.strip() for x in f if x.strip()]
    done = load_done_ids(out_file)
    todo = [i for i in ids if i not in done]
    print(f"[{(time.strftime('%F %T'))}] shard={len(ids)} done={len(done)} todo={len(todo)} workers={workers} gap={gap}", flush=True)
    if not todo:
        return

    local = threading.local()
    counter = [0]
    t0 = time.time()

    def worker(shard):
        if not hasattr(local, "s"):
            local.s = requests.Session()
            local.s.headers.update(HEADERS)
        for i in shard:
            res = fetch_link(local.s, i)
            with LOCK:
                with open(out_file, "a", encoding="utf-8") as f:
                    f.write(json.dumps(res, ensure_ascii=False) + "\n")
                if res["status"] == "成功":
                    STATS["ok"] += 1
                else:
                    STATS["fail"] += 1
                counter[0] += 1
                if counter[0] % 100 == 0:
                    el = time.time() - t0
                    rate = counter[0] / el if el else 0
                    eta = (len(todo) - counter[0]) / rate if rate else 0
                    print(f"[{time.strftime('%F %T')}] 进度 {counter[0]}/{len(todo)} ok:{STATS['ok']} "
                          f"fail:{STATS['fail']} 429:{STATS['retry']} 速率:{rate:.2f}/s 剩余:{eta/3600:.2f}h", flush=True)
            time.sleep(gap)

    shards = [todo[k::workers] for k in range(workers)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        list(ex.map(worker, shards))
    print(f"[{time.strftime('%F %T')}] 完成 ok:{STATS['ok']} fail:{STATS['fail']} 用时:{(time.time()-t0)/3600:.2f}h", flush=True)


if __name__ == "__main__":
    main()
