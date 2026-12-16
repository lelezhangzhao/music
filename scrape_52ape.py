#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""抓取 52ape.com 全站音乐元数据与网盘下载链接，输出 Excel (.xlsx)。"""
import concurrent.futures
import html
import json
import os
import re
import sys
import threading
import time
import xml.etree.ElementTree as ET
import zipfile
from urllib.parse import urljoin

import requests

BASE = "https://www.52ape.com"
HEADERS = {
    "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
    "Accept-Language": "zh-CN,zh;q=0.9",
}
PROGRESS = "/tmp/52ape_progress.jsonl"
LOCK = threading.Lock()
COUNT = {"ok": 0, "fail": 0}


def make_session():
    s = requests.Session()
    s.headers.update(HEADERS)
    return s


def fetch_sitemap_ids(session):
    ids = []
    r = session.get(f"{BASE}/sitemap.xml", timeout=30)
    locs = re.findall(r"<loc>(.*?)</loc>", r.text)
    for loc in locs:
        if "/sitemap_" in loc:
            for attempt in range(3):
                try:
                    rr = session.get(loc, timeout=30)
                    ids += re.findall(r"/d/(\d+)\.html", rr.text)
                    break
                except Exception:
                    time.sleep(2)
    # 去重并按 id 排序
    seen, out = set(), []
    for i in ids:
        if i not in seen:
            seen.add(i)
            out.append(i)
    return out


def parse_detail(text):
    data = {}
    m = re.search(r'DETAIL_TITLE\s*=\s*"(.*?)";', text)
    data["标题"] = html.unescape(m.group(1)) if m else ""
    if not data["标题"]:
        m = re.search(r"<title>(.*?)</title>", text, re.S)
        data["标题"] = html.unescape(m.group(1).split("_")[0].strip()) if m else ""
    pairs = re.findall(r"<dt>(.*?)</dt>\s*<dd>(.*?)</dd>", text, re.S)
    fields = {}
    for k, v in pairs:
        k = re.sub(r"<[^>]+>", "", k).strip()
        v = re.sub(r"<[^>]+>", "", v).strip()
        fields[k] = html.unescape(v)
    data["歌手"] = fields.get("歌手", "")
    data["音质"] = fields.get("音质", "")
    data["格式"] = fields.get("格式", "")
    data["语种"] = fields.get("语种", "")
    data["分类"] = fields.get("分类", "")
    data["更新时间"] = fields.get("更新时间", "")
    return data


def fetch_one(item_id, session):
    page_url = f"{BASE}/d/{item_id}.html"
    result = {"id": item_id, "详情页": page_url, "标题": "", "歌手": "", "音质": "",
              "格式": "", "语种": "", "分类": "", "更新时间": "", "网盘链接": "",
              "提取码": "", "网盘": "", "状态": "", "错误": ""}
    # 1. 详情页（带重试）
    detail = None
    for attempt in range(3):
        try:
            r = session.get(page_url, timeout=25)
            if r.status_code == 200:
                detail = parse_detail(r.text)
                break
            result["错误"] = f"detail_http_{r.status_code}"
        except Exception as e:
            result["错误"] = f"detail_err:{type(e).__name__}"
        time.sleep(1.5 * (attempt + 1))
    if detail is None:
        result["状态"] = "详情页获取失败"
        return result
    result.update(detail)

    # 2. 网盘链接接口（必须带 Referer）
    api = f"{BASE}/api/search/getUrl"
    for attempt in range(3):
        try:
            r = session.get(api, params={"id": item_id}, timeout=25,
                            headers={"Referer": page_url, "X-Requested-With": "XMLHttpRequest"})
            j = r.json()
            if j.get("code") == 200 and isinstance(j.get("data"), dict):
                d = j["data"]
                result["网盘链接"] = d.get("url") or ""
                result["提取码"] = d.get("code") or ""
                result["网盘"] = netdisk_name(d.get("url") or "")
                if not result["标题"] and d.get("title"):
                    result["标题"] = d.get("title")
                result["状态"] = "成功"
                return result
            result["错误"] = f"api:{j.get('code')}:{j.get('message', '')}"
        except Exception as e:
            result["错误"] = f"api_err:{type(e).__name__}"
        time.sleep(1.5 * (attempt + 1))
    result["状态"] = "链接获取失败"
    return result


def netdisk_name(url):
    host = re.sub(r"^https?://([^/]+).*$", r"\1", url) if url else ""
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


def load_done():
    done = {}
    if os.path.exists(PROGRESS):
        with open(PROGRESS, "r", encoding="utf-8") as f:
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


def main():
    limit = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    workers = int(sys.argv[2]) if len(sys.argv) > 2 else 12

    session = make_session()
    print("获取 sitemap 列表...", flush=True)
    ids = fetch_sitemap_ids(session)
    print(f"共 {len(ids)} 个资源", flush=True)
    if limit:
        ids = ids[:limit]

    done = load_done()
    if not limit:
        todo = [i for i in ids if i not in done or done[i].get("状态") != "成功"]
    else:
        todo = [i for i in ids if i not in done]
    print(f"已完成 {len(done)}，待抓取 {len(todo)}", flush=True)

    local = threading.local()

    def worker(item_id):
        if not hasattr(local, "s"):
            local.s = make_session()
        res = fetch_one(item_id, local.s)
        with LOCK:
            with open(PROGRESS, "a", encoding="utf-8") as f:
                f.write(json.dumps(res, ensure_ascii=False) + "\n")
            if res["状态"] == "成功":
                COUNT["ok"] += 1
            else:
                COUNT["fail"] += 1
            n = COUNT["ok"] + COUNT["fail"]
            if n % 200 == 0:
                print(f"进度 {n}/{len(todo)} 成功:{COUNT['ok']} 失败:{COUNT['fail']}", flush=True)
        return res

    t0 = time.time()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        list(ex.map(worker, todo))
    print(f"抓取结束，用时 {time.time() - t0:.1f}s，成功 {COUNT['ok']}，失败 {COUNT['fail']}", flush=True)


if __name__ == "__main__":
    main()
