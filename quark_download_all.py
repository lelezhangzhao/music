#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""批量下载 52ape Excel 中的夸克网盘链接：
对每个分享：解析分享文件 -> 转存到自己的夸克网盘目录 -> 获取下载直链 -> 下载到本地目录。
支持断点续跑（download_state.jsonl）与多线程。
"""
import argparse
import json
from collections import deque
import os
import queue
import re
import sys
import threading
import time
import xml.etree.ElementTree as ET
import zipfile

import requests

WORKDIR = os.path.dirname(os.path.abspath(__file__))
EXCEL = os.path.join(WORKDIR, "52ape全部音乐列表.xlsx")
COOKIE_FILE = os.path.join(WORKDIR, ".quark_cookie")
STATE_FILE = os.path.join(WORKDIR, "download_state.jsonl")
PROGRESS_FILE = os.path.join(WORKDIR, "download_progress.json")
FOLDER_CACHE = "/tmp/quark_drive_folder.txt"
DEFAULT_DEST = os.path.join(WORKDIR, "downloads")
LOG = "/tmp/quark_dl.log"

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
      "quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 "
      "Safari/537.36 Channel/pckk_other_ch")
H_TOKEN = "https://drive-h.quark.cn/1/clouddrive/share/sharepage/token?pr=ucpro&fr=pc&uc_param_str="
H_DETAIL = "https://drive-h.quark.cn/1/clouddrive/share/sharepage/detail"
H_SAVE = "https://drive-pc.quark.cn/1/clouddrive/share/sharepage/save?pr=ucpro&fr=pc"
H_TASK = "https://drive-pc.quark.cn/1/clouddrive/task"
H_FILE_DL = "https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc"
H_SHARE_DL = "https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc&sys=win32&ve=6.9.7.761"
H_FILE_SORT = "https://drive-pc.quark.cn/1/clouddrive/file/sort"
H_MKDIR = "https://drive-pc.quark.cn/1/clouddrive/file?pr=ucpro&fr=pc"
H_MEMBER = "https://drive-pc.quark.cn/1/clouddrive/member"

DRIVE_FOLDER_NAME = "52ape音乐"
PAGE_SIZE = 50
SAVE_BATCH = 50

_lock = threading.Lock()
_counters = {"done": 0, "failed": 0, "gone": 0, "files": 0, "bytes": 0, "todo": 0, "total": 0}
_auth_bad = threading.Event()
_disk_full = threading.Event()
_min_free_bytes = [0]
_start_time = time.time()
_downloaded_bytes = [0]
_session_done = [0]
_auth_streak = [0]
_auth_streak_lock = threading.Lock()

_save_lock = threading.Lock()
_save_next_ts = [0.0]
_save_blocked_until = [0.0]
_save_interval = [3.0]
_save_block_logged = [0.0]
SAVE_INTERVAL_FILE = os.path.join(WORKDIR, "save_interval.txt")
DIRECT_MODE = [True]


def log(msg):
    line = "[%s] %s" % (time.strftime("%F %T"), msg)
    print(line, flush=True)
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except Exception:
        pass


class RetryableError(Exception):
    pass


class AuthError(Exception):
    pass


class DiskFullError(Exception):
    pass


class SkipShareError(Exception):
    pass


def free_bytes(path):
    try:
        st = os.statvfs(path)
        return st.f_bavail * st.f_frsize
    except OSError:
        return None


def load_cookie_pairs():
    if not os.path.exists(COOKIE_FILE):
        raise RuntimeError("缺少 Cookie 文件: %s" % COOKIE_FILE)
    raw = open(COOKIE_FILE, encoding="utf-8").read().strip()
    pairs = []
    for part in raw.split(";"):
        part = part.strip()
        if "=" in part:
            k, v = part.split("=", 1)
            pairs.append((k.strip(), v.strip()))
    return pairs


def make_session():
    s = requests.Session()
    s.headers.update({
        "User-Agent": UA,
        "Origin": "https://pan.quark.cn",
        "Referer": "https://pan.quark.cn/",
        "Accept": "application/json, text/plain, */*",
    })
    for k, v in load_cookie_pairs():
        s.cookies.set(k, v, domain=".quark.cn", path="/")
    return s


def persist_cookie(s):
    try:
        pairs = []
        seen = set()
        for c in s.cookies:
            if "quark.cn" in (c.domain or "") and c.name not in seen:
                seen.add(c.name)
                pairs.append("%s=%s" % (c.name, c.value))
        if pairs:
            with _lock:
                with open(COOKIE_FILE, "w", encoding="utf-8") as f:
                    f.write("; ".join(pairs))
                os.chmod(COOKIE_FILE, 0o600)
    except Exception:
        pass


def check_auth(j):
    code = j.get("code")
    msg = str(j.get("message", ""))
    if code in (40001, 10000) or "require login" in msg:
        with _auth_streak_lock:
            _auth_streak[0] += 1
            streak = _auth_streak[0]
        if streak >= 20:
            _auth_bad.set()
        raise RetryableError("guest401 streak=%d: %s" % (streak, str(j)[:160]))
    with _auth_streak_lock:
        _auth_streak[0] = 0


def api_post(s, url, body, params=None, timeout=20, retries=4):
    last = None
    for attempt in range(retries):
        try:
            r = s.post(url, json=body, params=params, timeout=timeout)
            j = r.json()
            check_auth(j)
            return j
        except Exception as e:
            last = e
            time.sleep(1.0 + attempt * 1.2)
            if _auth_bad.is_set():
                raise AuthError("登录态失效")
    raise RetryableError("POST失败 %s: %s" % (url.split("?")[0], last))


def api_get(s, url, params=None, timeout=20, retries=4):
    last = None
    for attempt in range(retries):
        try:
            r = s.get(url, params=params, timeout=timeout)
            j = r.json()
            check_auth(j)
            return j
        except Exception as e:
            last = e
            time.sleep(1.0 + attempt * 1.2)
            if _auth_bad.is_set():
                raise AuthError("登录态失效")
    raise RetryableError("GET失败 %s: %s" % (url.split("?")[0], last))


def get_drive_folder(s):
    """在网盘根目录找到或创建目标文件夹"""
    if os.path.exists(FOLDER_CACHE):
        fid = open(FOLDER_CACHE).read().strip()
        if fid:
            return fid
    j = api_get(s, H_FILE_SORT, params={
        "pr": "ucpro", "fr": "pc", "uc_param_str": "", "pdir_fid": "0",
        "_page": 1, "_size": 100, "_fetch_total": 1, "_fetch_sub_dirs": 0,
        "_sort": "file_type:asc,updated_at:desc"})
    if j.get("code") != 0:
        raise RuntimeError("列根目录失败: %s" % str(j)[:200])
    for it in (j.get("data") or {}).get("list") or []:
        if it.get("dir") and it.get("file_name") == DRIVE_FOLDER_NAME:
            fid = it["fid"]
            open(FOLDER_CACHE, "w").write(fid)
            return fid
    mk = api_post(s, H_MKDIR, {"pdir_fid": "0", "file_name": DRIVE_FOLDER_NAME, "dir_path": "", "dir_init_lock": False})
    if mk.get("code") != 0:
        # 可能并发已创建，重试查找
        j2 = api_get(s, H_FILE_SORT, params={
            "pr": "ucpro", "fr": "pc", "uc_param_str": "", "pdir_fid": "0",
            "_page": 1, "_size": 100, "_fetch_total": 1, "_fetch_sub_dirs": 0,
            "_sort": "file_type:asc,updated_at:desc"})
        for it in (j2.get("data") or {}).get("list") or []:
            if it.get("dir") and it.get("file_name") == DRIVE_FOLDER_NAME:
                fid = it["fid"]
                open(FOLDER_CACHE, "w").write(fid)
                return fid
        raise RuntimeError("创建网盘目录失败: %s" % str(mk)[:200])
    fid = (mk.get("data") or {}).get("fid")
    if not fid:
        raise RuntimeError("创建网盘目录无 fid: %s" % str(mk)[:200])
    open(FOLDER_CACHE, "w").write(fid)
    log("已创建网盘目录 %s fid=%s" % (DRIVE_FOLDER_NAME, fid))
    return fid


def parse_pwd_id(url):
    m = re.search(r"/s/([0-9a-zA-Z]+)", url or "")
    if not m:
        raise ValueError("无法解析分享ID: %s" % url)
    return m.group(1)


def list_share_files(s, pwd_id, stoken):
    """递归列出分享中的所有文件"""
    files = []

    def walk(pdir_fid, prefix, depth=0):
        if depth > 8:
            return
        page = 1
        while True:
            j = api_get(s, H_DETAIL, params={
                "pr": "ucpro", "fr": "pc", "uc_param_str": "",
                "pwd_id": pwd_id, "stoken": stoken, "pdir_fid": pdir_fid,
                "force": 0, "_page": page, "_size": PAGE_SIZE,
                "_fetch_banner": 0, "_fetch_share": 1, "_fetch_total": 1,
                "_sort": "file_type:asc,file_name:asc"})
            if j.get("code") != 0:
                raise RetryableError("获取分享文件列表失败 code=%s msg=%s" % (j.get("code"), j.get("message")))
            data = j.get("data") or {}
            lst = data.get("list") or []
            for it in lst:
                if it.get("dir"):
                    walk(it["fid"], prefix + (it.get("file_name") or "dir") + "/", depth + 1)
                else:
                    files.append({
                        "fid": it["fid"],
                        "token": it.get("share_fid_token") or it.get("fid_token") or "",
                        "name": it.get("file_name") or ("file_%s" % it["fid"]),
                        "rel": prefix + (it.get("file_name") or "file"),
                        "size": int(it.get("size") or 0),
                    })
            total = ((j.get("metadata") or {}).get("_total")
                     or data.get("total") or len(lst))
            if len(lst) < PAGE_SIZE or page * PAGE_SIZE >= int(total or 0):
                break
            page += 1

    walk("0", "")
    return files


def _wait_save_slot():
    """全局转存限速：两次转存请求间隔不小于 _save_interval；若被封禁则等到解封"""
    while True:
        now = time.time()
        blocked = _save_blocked_until[0] - now
        if blocked > 0:
            time.sleep(min(blocked, 2.0))
            continue
        with _save_lock:
            wait = _save_next_ts[0] - now
            if wait <= 0:
                _save_next_ts[0] = now + _save_interval[0]
                return
        time.sleep(min(wait, 1.0))


def _parse_forbidden_until(j):
    meta = j.get("metadata") or {}
    sc = meta.get("share_control") or {}
    ft = sc.get("forbidden_to") or meta.get("forbidden_to")
    if isinstance(ft, (int, float)) and ft > 0:
        if ft > 1e12:
            ft = ft / 1000.0
        return float(ft)
    return time.time() + 600


def _register_save_ban(j, wid_hint=""):
    until = _parse_forbidden_until(j)
    now = time.time()
    if until > _save_blocked_until[0]:
        _save_blocked_until[0] = until + 3.0
    if now - _save_block_logged[0] > 5:
        _save_block_logged[0] = now
        # 自适应降速：封禁后拉长间隔
        new_iv = min(12.0, max(_save_interval[0] * 1.5, _save_interval[0] + 0.5))
        if new_iv > _save_interval[0]:
            _save_interval[0] = new_iv
            try:
                with open(SAVE_INTERVAL_FILE, "w") as f:
                    f.write(str(round(new_iv, 2)))
            except Exception:
                pass
        log("转存功能被临时封禁，暂停至 %s（转存间隔调整为 %.1fs）" % (
            time.strftime("%F %T", time.localtime(max(until, now))), _save_interval[0]))


def save_files_to_drive(s, pwd_id, stoken, files_chunk, target_fid):
    """转存一批文件，返回转存后的新 fid 列表（与输入顺序一致）"""
    body = {
        "fid_list": [f["fid"] for f in files_chunk],
        "fid_token_list": [f["token"] for f in files_chunk],
        "to_pdir_fid": target_fid,
        "pwd_id": pwd_id,
        "stoken": stoken,
        "pdir_fid": "0",
        "scene": "link",
    }
    while True:
        _wait_save_slot()
        j = api_post(s, H_SAVE, body)
        code = j.get("code")
        tr = ((j.get("data") or {}).get("task_resp") or {}) if code == 0 else {}
        if code == 41030 or tr.get("code") == 41030:
            _register_save_ban(j if code == 41030 else tr)
            continue
        if code != 0:
            if code == 23018:
                time.sleep(20)
            raise RetryableError("转存失败 code=%s msg=%s" % (code, j.get("message")))
        break
    data = j.get("data") or {}
    # 同步返回结果
    if tr:
        if tr.get("code") not in (0, None):
            if tr.get("code") == 41030:
                _register_save_ban(tr)
                return save_files_to_drive(s, pwd_id, stoken, files_chunk, target_fid)
            raise RetryableError("转存失败(task_resp) code=%s msg=%s" % (tr.get("code"), tr.get("message")))
        sf = ((tr.get("data") or {}).get("save_as") or {}).get("save_as_top_fids") or []
        if sf:
            return sf
    task_id = data.get("task_id")
    if not task_id:
        raise RetryableError("转存无 task_id: %s" % str(j)[:200])
    deadline = time.time() + 180
    while time.time() < deadline:
        t = api_get(s, H_TASK, params={"pr": "ucpro", "fr": "pc", "uc_param_str": "", "task_id": task_id})
        td = t.get("data") or {}
        status = td.get("status")
        if status == 2 or status == 1:
            sa = td.get("save_as") or {}
            sf = sa.get("save_as_top_fids") or sa.get("save_as_select_top_fids") or []
            if sf:
                return sf
            if status == 2:
                return []
        if status == 3:
            raise RetryableError("转存任务失败: %s" % str(t)[:200])
        time.sleep(0.6)
    raise RetryableError("转存任务超时 task_id=%s" % task_id)


def get_download_links(s, fids):
    res = {}
    for i in range(0, len(fids), SAVE_BATCH):
        chunk = fids[i:i + SAVE_BATCH]
        j = api_post(s, H_FILE_DL, {"fids": chunk})
        if j.get("code") != 0:
            code = j.get("code")
            if code == 23018:
                time.sleep(20)
            raise RetryableError("获取直链失败 code=%s msg=%s" % (code, j.get("message")))
        for it in j.get("data") or []:
            res[it.get("fid")] = it
    return res


def get_share_download_links(s, pwd_id, stoken, files_chunk):
    """直接针对分享链接获取下载直链（无需转存到网盘）"""
    body = {
        "fids": [f["fid"] for f in files_chunk],
        "fids_token": [f["token"] for f in files_chunk],
        "pwd_id": pwd_id,
        "stoken": stoken,
        "speedup_session": "",
        "token": "",
    }
    j = api_post(s, H_SHARE_DL, body)
    if j.get("code") != 0:
        code = j.get("code")
        if code == 23018:
            time.sleep(5)
        err = RetryableError("获取直链失败 code=%s msg=%s" % (code, j.get("message")))
        err.code = code
        raise err
    res = {}
    data = j.get("data") or []
    for idx, it in enumerate(data):
        fid = it.get("fid") or (files_chunk[idx]["fid"] if idx < len(files_chunk) else "")
        if fid:
            res[fid] = it
    return res


def sanitize_filename(name, max_len=150, max_bytes=180):
    name = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "_", name).strip().strip(".")
    name = name.replace("\n", " ").replace("\r", " ")
    if not name:
        name = "unnamed"
    if len(name) > max_len:
        root, ext = os.path.splitext(name)
        keep = max_len - len(ext)
        name = root[:keep] + ext
    if len(name.encode("utf-8")) > max_bytes:
        root, ext = os.path.splitext(name)
        ext_b = ext.encode("utf-8")
        if len(ext_b) > max_bytes:
            root, ext_b = name, b""
        limit = max_bytes - len(ext_b)
        raw = root.encode("utf-8")[:limit]
        while raw:
            try:
                root = raw.decode("utf-8")
                break
            except UnicodeDecodeError:
                raw = raw[:-1]
        else:
            root = ""
        name = root + ext_b.decode("utf-8", errors="ignore")
    return name


def download_one(s, url, path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    part = path + ".part"
    for attempt in range(4):
        try:
            existing = os.path.getsize(part) if os.path.exists(part) else 0
            headers = {"Referer": "https://pan.quark.cn/", "User-Agent": UA}
            if existing > 0:
                headers["Range"] = "bytes=%d-" % existing
            r = s.get(url, headers=headers, stream=True, timeout=(15, 90))
            if r.status_code == 416 and existing > 0:
                r.close()
                os.replace(part, path)
                return os.path.getsize(path)
            if r.status_code not in (200, 206):
                r.close()
                raise RetryableError("下载HTTP %s" % r.status_code)
            mode = "ab" if (r.status_code == 206 and existing > 0) else "wb"
            checked = 0
            with open(part, mode) as f:
                for chunk in r.iter_content(chunk_size=256 * 1024):
                    if not chunk:
                        continue
                    if _min_free_bytes[0] > 0:
                        checked += len(chunk)
                        if checked >= 8 * 1024 * 1024:
                            checked = 0
                            fb = free_bytes(os.path.dirname(path))
                            if fb is not None and fb < _min_free_bytes[0]:
                                r.close()
                                raise DiskFullError("可用空间不足（剩余 %.2fGB，保留 %.2fGB）" % (
                                    fb / 1e9, _min_free_bytes[0] / 1e9))
                    f.write(chunk)
                    with _lock:
                        _downloaded_bytes[0] += len(chunk)
            r.close()
            if not os.path.exists(part):
                raise RetryableError("下载后文件不存在")
            os.replace(part, path)
            return os.path.getsize(path)
        except AuthError:
            raise
        except DiskFullError:
            raise
        except Exception as e:
            if attempt == 3:
                raise RetryableError("下载失败: %s" % e)
            time.sleep(1.0 + attempt)
    raise RetryableError("下载失败(重试耗尽)")


def prepare_share(s, rid, url):
    """解析分享链接并列出文件；返回 (pwd_id, stoken, files) 或 gone 记录 dict"""
    pwd_id = parse_pwd_id(url)
    t = api_post(s, H_TOKEN, {"pwd_id": pwd_id, "passcode": ""})
    if t.get("code") != 0:
        return {"id": rid, "status": "gone", "error": "token:%s:%s" % (t.get("code"), t.get("message")), "ts": int(time.time())}
    stoken = (t.get("data") or {}).get("stoken") or ""
    files = list_share_files(s, pwd_id, stoken)
    if not files:
        return {"id": rid, "status": "gone", "error": "empty_share", "ts": int(time.time())}
    return pwd_id, stoken, files


def download_share(s, rid, pwd_id, stoken, files, target_fid, dest_dir, single_batch=True):
    """下载已解析好的分享文件，返回 done 记录 dict"""
    if _min_free_bytes[0] > 0:
        need = sum(int(f.get("size") or 0) for f in files)
        fb = free_bytes(dest_dir)
        if fb is not None and need > 0 and need > fb - _min_free_bytes[0]:
            raise SkipShareError("分享过大跳过（需要 %.2fGB，可用 %.2fGB，保留 %.2fGB）" % (
                need / 1e9, fb / 1e9, _min_free_bytes[0] / 1e9))
    total_saved = []
    local_files = []
    total_bytes = 0
    multi = len(files) > 1
    if DIRECT_MODE[0]:
        # 已完整下载的文件（大小与分享一致）直接跳过，只对剩余文件取直链
        pending = []
        skipped = 0
        for orig in files:
            if multi:
                path = os.path.join(dest_dir, str(rid), sanitize_filename(orig["rel"]))
            else:
                path = os.path.join(dest_dir, "%s_%s" % (rid, sanitize_filename(orig["name"])))
            exp = int(orig.get("size") or 0)
            if exp > 0 and os.path.isfile(path) and os.path.getsize(path) == exp:
                skipped += 1
                total_bytes += exp
                local_files.append(os.path.relpath(path, dest_dir))
            else:
                pending.append((orig, path))
        if skipped:
            log("id=%s 已有 %d/%d 个文件完整，跳过并续传剩余 %d 个" % (rid, skipped, len(files), len(pending)))
        for i in range(0, len(pending), SAVE_BATCH):
            item_chunk = pending[i:i + SAVE_BATCH]
            chunk = [p[0] for p in item_chunk]
            for tries in range(4):
                try:
                    links = get_share_download_links(s, pwd_id, stoken, chunk)
                    break
                except RetryableError as e:
                    if getattr(e, "code", None) != 41016 or tries == 3:
                        raise
                    log("id=%s stoken过期(code=41016)，刷新后重试(第%d次)" % (rid, tries + 1))
                    t = api_post(s, H_TOKEN, {"pwd_id": pwd_id, "passcode": ""})
                    if t.get("code") != 0:
                        raise RetryableError("刷新stoken失败 code=%s msg=%s" % (t.get("code"), t.get("message")))
                    stoken = (t.get("data") or {}).get("stoken") or ""
                    time.sleep(1.0)
            for orig, path in item_chunk:
                info = links.get(orig["fid"]) or links.get((orig["fid"] or ""))
                if not info:
                    raise RetryableError("未获取到直链 fid=%s" % orig["fid"])
                dl_url = info.get("download_url") or info.get("downloadUrl")
                if not dl_url:
                    raise RetryableError("直链为空 fid=%s" % orig["fid"])
                size = download_one(s, dl_url, path)
                total_bytes += size
                local_files.append(os.path.relpath(path, dest_dir))
        return {"id": rid, "status": "done", "files": local_files, "saved_fids": [],
                "bytes": total_bytes, "mode": "direct", "ts": int(time.time())}
    for i in range(0, len(files), SAVE_BATCH):
        chunk = files[i:i + SAVE_BATCH]
        saved_fids = save_files_to_drive(s, pwd_id, stoken, chunk, target_fid)
        if len(saved_fids) != len(chunk):
            # 尝试按 fid 对应失败：记录错误
            if not saved_fids:
                raise RetryableError("转存返回空 fid 列表")
        total_saved.extend(saved_fids)
        links = get_download_links(s, saved_fids)
        # 建立 新fid -> 原始文件 映射
        for idx, sfid in enumerate(saved_fids):
            orig = chunk[idx] if idx < len(chunk) else chunk[-1]
            info = links.get(sfid)
            if not info and len(saved_fids) == len(chunk):
                info = links.get(sfid)
            if not info:
                raise RetryableError("未获取到直链 fid=%s" % sfid)
            dl_url = info.get("download_url") or info.get("downloadUrl")
            if not dl_url:
                raise RetryableError("直链为空 fid=%s" % sfid)
            fname = sanitize_filename(orig["name"])
            if multi:
                rel = sanitize_filename(orig["rel"])
                path = os.path.join(dest_dir, str(rid), rel)
            else:
                path = os.path.join(dest_dir, "%s_%s" % (rid, fname))
            size = download_one(s, dl_url, path)
            total_bytes += size
            local_files.append(os.path.relpath(path, dest_dir))
        if not single_batch and i + SAVE_BATCH < len(files):
            time.sleep(0.2)
    return {"id": rid, "status": "done", "files": local_files, "saved_fids": total_saved,
            "bytes": total_bytes, "ts": int(time.time())}


def process_share(s, rid, title, url, target_fid, dest_dir, single_batch=True):
    """处理单个分享链接，返回记录 dict"""
    prep = prepare_share(s, rid, url)
    if isinstance(prep, dict):
        return prep
    pwd_id, stoken, files = prep
    return download_share(s, rid, pwd_id, stoken, files, target_fid, dest_dir, single_batch)


def load_excel_links():
    z = zipfile.ZipFile(EXCEL)
    root = ET.fromstring(z.read("xl/worksheets/sheet1.xml"))
    ns = {"m": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}
    rows = root.findall(".//m:sheetData/m:row", ns)
    items = []
    for r in rows[1:]:
        cells = []
        for c in r.findall("m:c", ns):
            t = c.find(".//m:t", ns)
            if t is not None:
                cells.append(t.text or "")
            else:
                v = c.find("m:v", ns)
                cells.append(v.text if v is not None and v.text else "")
        if len(cells) < 12:
            continue
        url = cells[8].strip()
        if not url.startswith("https://pan.quark.cn/s/"):
            continue
        items.append({"id": cells[0].strip(), "title": cells[1], "url": url})
    return items


_excel_del_lock = threading.Lock()
_excel_del_pending = set()
_excel_del_since = [0.0]
_EXCEL_DEL_THRESHOLD = 10
_EXCEL_DEL_MAX_WAIT = 30.0


def delete_excel_rows(ids):
    """从 Excel 删除指定 ID 的行；失败时放回待清理队列稍后重试。"""
    ids = [str(x).strip() for x in ids if str(x).strip()]
    if not ids:
        return 0
    try:
        import make_excel
        n = make_excel.delete_xlsx_rows(EXCEL, ids)
        if n:
            log("已从 Excel 删除 %d 条失效记录: %s" % (n, ",".join(ids)))
        return n
    except Exception as e:
        log("从 Excel 删除失效记录失败(%d条): %s" % (len(ids), e))
        with _excel_del_lock:
            _excel_del_pending.update(ids)
            _excel_del_since[0] = time.time()
        return 0


def flush_excel_deletes(force=False):
    """批量把失效记录从 Excel 删除；未达阈值时最多等待 _EXCEL_DEL_MAX_WAIT 秒。"""
    with _excel_del_lock:
        if not _excel_del_pending:
            return 0
        if not force and len(_excel_del_pending) < _EXCEL_DEL_THRESHOLD:
            if time.time() - _excel_del_since[0] < _EXCEL_DEL_MAX_WAIT:
                return 0
        ids = sorted(_excel_del_pending)
        _excel_del_pending.clear()
        _excel_del_since[0] = 0.0
    return delete_excel_rows(ids)


def queue_excel_delete(rid):
    """记入失效(gone)待清理队列，累计到阈值或等待超时后从 Excel 删除。"""
    with _excel_del_lock:
        _excel_del_pending.add(str(rid))
        if not _excel_del_since[0]:
            _excel_del_since[0] = time.time()
    flush_excel_deletes()


def cleanup_parts(rid, dest_dir):
    """清理某 id 失败/失效后残留的 .part 临时文件与空目录，返回清理文件数。"""
    rid = str(rid)
    removed = 0
    try:
        for name in os.listdir(dest_dir):
            if name.startswith(rid + "_") and name.endswith(".part"):
                try:
                    os.remove(os.path.join(dest_dir, name))
                    removed += 1
                except OSError:
                    pass
    except OSError:
        pass
    sub = os.path.join(dest_dir, rid)
    if os.path.isdir(sub):
        for root, dirs, files in os.walk(sub):
            for name in files:
                if name.endswith(".part"):
                    try:
                        os.remove(os.path.join(root, name))
                        removed += 1
                    except OSError:
                        pass
        for root, dirs, files in os.walk(sub, topdown=False):
            try:
                if not os.listdir(root):
                    os.rmdir(root)
            except OSError:
                pass
    if removed:
        log("已清理 id=%s 残留 .part 文件 %d 个" % (rid, removed))
    return removed


def load_state():
    state = {}
    if os.path.exists(STATE_FILE):
        for line in open(STATE_FILE, encoding="utf-8", errors="ignore"):
            line = line.strip()
            if not line:
                continue
            try:
                r = json.loads(line)
                state[str(r["id"])] = r
            except Exception:
                pass
    return state


def write_progress(extra=None):
    with _lock:
        snap = dict(_counters)
    elapsed = max(1.0, time.time() - _start_time)
    snap["elapsed_sec"] = int(elapsed)
    snap["rate_per_min"] = round(_session_done[0] / elapsed * 60, 2)
    snap["bytes"] = _downloaded_bytes[0]
    snap["gb_downloaded"] = round(_downloaded_bytes[0] / 1e9, 3)
    snap["mbps"] = round(_downloaded_bytes[0] / elapsed / 1e6, 2)
    snap["updated_at"] = time.strftime("%F %T")
    if extra:
        snap.update(extra)
    try:
        with open(PROGRESS_FILE + ".tmp", "w", encoding="utf-8") as f:
            json.dump(snap, f, ensure_ascii=False, indent=1)
        os.replace(PROGRESS_FILE + ".tmp", PROGRESS_FILE)
    except Exception:
        pass


def main():
    global PROGRESS_FILE, LOG, STATE_FILE
    ap = argparse.ArgumentParser()
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--dest", default=DEFAULT_DEST)
    ap.add_argument("--max-retries", type=int, default=3)
    ap.add_argument("--max-total-attempts", type=int, default=0,
                    help="失败项累计尝试次数上限（默认等于 --max-retries），达到后不再重试")
    ap.add_argument("--ids", default="")
    ap.add_argument("--save-interval", type=float, default=3.0)
    ap.add_argument("--retry-failed", action="store_true",
                    help="重试累计尝试次数未达上限的失败项")
    ap.add_argument("--mode", choices=["direct", "save"], default="direct")
    ap.add_argument("--progress-file", default=PROGRESS_FILE)
    ap.add_argument("--log-file", default=LOG)
    ap.add_argument("--state-file", default=STATE_FILE)
    ap.add_argument("--large-threshold-mb", type=float, default=100.0,
                    help="单分享总大小达到该值视为大文件，默认100MB")
    ap.add_argument("--min-free-gb", type=float, default=10.0,
                    help="磁盘可用空间低于该值时暂停下载，默认10GB；0 表示不检查")
    args = ap.parse_args()

    PROGRESS_FILE = args.progress_file
    LOG = args.log_file
    STATE_FILE = args.state_file
    max_total = args.max_total_attempts if args.max_total_attempts > 0 else args.max_retries

    _min_free_bytes[0] = int(args.min_free_gb * 1e9) if args.min_free_gb > 0 else 0
    if _min_free_bytes[0] > 0:
        log("磁盘空间保护: 可用空间低于 %.1fGB 时暂停或跳过放不下的分享" % args.min_free_gb)

    DIRECT_MODE[0] = (args.mode == "direct")
    log("模式=%s" % ("direct(分享直链，不转存)" if DIRECT_MODE[0] else "save(先转存网盘再下载)"))

    _save_interval[0] = max(1.0, args.save_interval)
    if os.path.exists(SAVE_INTERVAL_FILE):
        try:
            _save_interval[0] = max(_save_interval[0], float(open(SAVE_INTERVAL_FILE).read().strip()))
        except Exception:
            pass
    log("转存限速间隔=%.1fs" % _save_interval[0])

    os.makedirs(args.dest, exist_ok=True)
    log("启动: workers=%s limit=%s dest=%s" % (args.workers, args.limit, args.dest))
    log("大小文件调度: 大文件阈值=%.0fMB；小文件未完成时最多%d线程下大文件，小文件完成后%d线程下大文件" % (
        args.large_threshold_mb, min(4, args.workers), args.workers))

    links = load_excel_links()
    state = load_state()
    rid_filter = set(x.strip() for x in args.ids.split(",") if x.strip()) if args.ids else None

    todo = []
    done_cnt = gone_cnt = fail_perm = 0
    for it in links:
        rid = str(it["id"])
        if rid_filter and rid not in rid_filter:
            continue
        st = state.get(rid)
        if st and st.get("status") in ("done", "gone"):
            if st.get("status") == "done":
                done_cnt += 1
            else:
                gone_cnt += 1
            continue
        if st and st.get("status") == "failed":
            if not args.retry_failed or int(st.get("attempts") or 0) >= max_total:
                fail_perm += 1
                continue
        todo.append(it)
    if args.limit > 0:
        todo = todo[:args.limit]
    _counters.update({"done": done_cnt, "gone": gone_cnt, "failed": fail_perm, "todo": len(todo), "total": len(links)})
    log("总链接=%d 已下载=%d 已失效=%d 永久失败=%d 本次待处理=%d" % (len(links), done_cnt, gone_cnt, fail_perm, len(todo)))
    if not todo:
        write_progress({"state": "nothing_to_do"})
        return

    main_sess = make_session()
    mj = api_get(main_sess, H_MEMBER, params={"pr": "ucpro", "fr": "pc", "fetch_identity": True})
    if mj.get("code") != 0:
        log("验证登录失败: %s" % str(mj)[:200])
        sys.exit(2)
    d = mj.get("data") or {}
    log("登录账号: %s 会员=%s 总空间=%.2fTB 已用=%.2fGB" % (
        d.get("nickname"), d.get("member_type"),
        (d.get("total_capacity") or 0) / 1e12, (d.get("use_capacity") or 0) / 1e9))
    target_fid = get_drive_folder(main_sess)
    log("网盘目标目录 fid=%s" % target_fid)
    main_sess.close()

    state_lock = threading.Lock()
    work_cond = threading.Condition()
    pending_q = deque(todo)
    large_q = deque()
    sched = {"active_large": 0, "pending_inflight": 0}
    large_threshold = int(args.large_threshold_mb * 1024 * 1024)
    large_limit_while_small = min(4, args.workers)

    def next_task():
        """返回 ("large"|"pending", item) 或 (None, None)；large 任务已占好并发名额"""
        with work_cond:
            while True:
                if _auth_bad.is_set() or _disk_full.is_set():
                    return None, None
                small_phase = bool(pending_q) or sched["pending_inflight"] > 0
                limit = large_limit_while_small if small_phase else args.workers
                if large_q and sched["active_large"] < limit:
                    sched["active_large"] += 1
                    return "large", large_q.popleft()
                if pending_q:
                    sched["pending_inflight"] += 1
                    return "pending", pending_q.popleft()
                if sched["active_large"] == 0 and sched["pending_inflight"] == 0:
                    return None, None
                work_cond.wait(timeout=1.0)

    def save_record(rid, rec, attempts):
        if rec is None:
            rec = {"id": rid, "status": "failed", "attempts": attempts, "error": "max_retry", "ts": int(time.time())}
        else:
            rec["attempts"] = attempts
            if rec.get("status") == "failed" and rec.get("error") == "too_large":
                rec["attempts"] = max_total
        with state_lock:
            state[rid] = rec
            with open(STATE_FILE, "a", encoding="utf-8") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
            with _lock:
                if rec["status"] == "done":
                    _counters["done"] += 1
                    _session_done[0] += 1
                    _counters["files"] += len(rec.get("files") or [])
                elif rec["status"] == "gone":
                    _counters["gone"] += 1
                else:
                    _counters["failed"] += 1
                done_now = _counters["done"] + _counters["gone"] + _counters["failed"]
        return rec, done_now

    def log_and_progress(wid, rec, done_now, s):
        if rec["status"] == "done":
            log("[w%d] OK id=%s files=%d bytes=%d 进度=%d/%d" % (
                wid, rec["id"], len(rec.get("files") or []), rec.get("bytes") or 0,
                done_now, _counters["total"]))
        elif rec["status"] == "gone":
            log("[w%d] 失效 id=%s %s" % (wid, rec["id"], rec.get("error", "")))
            queue_excel_delete(rec["id"])
            cleanup_parts(rec["id"], args.dest)
        elif rec["status"] == "failed":
            log("[w%d] 失败 id=%s attempts=%s error=%s" % (
                wid, rec["id"], rec.get("attempts", 0), rec.get("error", "")))
            if int(rec.get("attempts") or 0) >= max_total:
                cleanup_parts(rec["id"], args.dest)
        if done_now % 10 == 0:
            write_progress()
            persist_cookie(s)

    def worker(wid):
        time.sleep(wid * 0.8)
        s = make_session()
        while not _auth_bad.is_set() and not _disk_full.is_set():
            task_type, it = next_task()
            if it is None:
                return
            rid = str(it["id"])
            attempts = 0
            prev = state.get(rid)
            if prev and prev.get("status") == "failed":
                attempts = int(prev.get("attempts") or 0)
            rec = None

            if task_type == "large":
                try:
                    while attempts < max_total and not _auth_bad.is_set() and not _disk_full.is_set():
                        attempts += 1
                        try:
                            rec = process_share(s, rid, it.get("title", ""), it["url"], target_fid, args.dest)
                            break
                        except AuthError as e:
                            log("认证失效，停止: %s" % e)
                            _auth_bad.set()
                            rec = None
                            break
                        except SkipShareError as e:
                            log("[w%d] 跳过 id=%s %s（记为 too_large，不再重试）" % (wid, rid, e))
                            rec = {"id": rid, "status": "failed", "error": "too_large", "ts": int(time.time())}
                            break
                        except DiskFullError as e:
                            log("[w%d] id=%s 磁盘空间不足，暂停: %s" % (wid, rid, e))
                            _disk_full.set()
                            rec = None
                            break
                        except Exception as e:
                            log("[w%d] id=%s 第%d次失败: %s" % (wid, rid, attempts, str(e)[:200]))
                            rec = None
                            time.sleep(1.5 * attempts)
                    if rec is None and _auth_bad.is_set():
                        with work_cond:
                            large_q.appendleft(it)
                            work_cond.notify_all()
                        return
                    if rec is None and _disk_full.is_set():
                        with work_cond:
                            large_q.appendleft(it)
                            work_cond.notify_all()
                        return
                    rec, done_now = save_record(rid, rec, attempts)
                    log_and_progress(wid, rec, done_now, s)
                finally:
                    with work_cond:
                        sched["active_large"] -= 1
                        work_cond.notify_all()
                continue

            # task_type == "pending": 先判断大小，小文件直接下；大文件转入 large_q 排队
            pending_released = False
            try:
                while attempts < max_total and not _auth_bad.is_set() and not _disk_full.is_set():
                    attempts += 1
                    try:
                        prep = prepare_share(s, rid, it["url"])
                        if isinstance(prep, dict):
                            rec = prep
                            break
                        pwd_id, stoken, files = prep
                        total_size = sum(int(f.get("size") or 0) for f in files)
                        if _min_free_bytes[0] > 0:
                            fb = free_bytes(args.dest)
                            if fb is not None and total_size > 0 and total_size > fb - _min_free_bytes[0]:
                                log("[w%d] 跳过 id=%s 分享过大（需要 %.2fGB，可用 %.2fGB），记为 too_large 不再重试" % (
                                    wid, rid, total_size / 1e9, fb / 1e9))
                                rec = {"id": rid, "status": "failed", "error": "too_large", "ts": int(time.time())}
                                break
                        if large_threshold > 0 and total_size >= large_threshold:
                            with work_cond:
                                sched["pending_inflight"] -= 1
                                pending_released = True
                                large_q.append(it)
                                work_cond.notify_all()
                            rec = "deferred"
                            break
                        rec = download_share(s, rid, pwd_id, stoken, files, target_fid, args.dest)
                        break
                    except AuthError as e:
                        log("认证失效，停止: %s" % e)
                        _auth_bad.set()
                        rec = None
                        break
                    except SkipShareError as e:
                        log("[w%d] 跳过 id=%s %s（记为 too_large，不再重试）" % (wid, rid, e))
                        rec = {"id": rid, "status": "failed", "error": "too_large", "ts": int(time.time())}
                        break
                    except DiskFullError as e:
                        log("[w%d] id=%s 磁盘空间不足，暂停: %s" % (wid, rid, e))
                        _disk_full.set()
                        rec = None
                        break
                    except Exception as e:
                        log("[w%d] id=%s 第%d次失败: %s" % (wid, rid, attempts, str(e)[:200]))
                        rec = None
                        time.sleep(1.5 * attempts)
                if rec == "deferred":
                    continue
                if rec is None and _auth_bad.is_set():
                    with work_cond:
                        pending_q.appendleft(it)
                        work_cond.notify_all()
                    return
                if rec is None and _disk_full.is_set():
                    with work_cond:
                        pending_q.appendleft(it)
                        work_cond.notify_all()
                    return
                rec, done_now = save_record(rid, rec, attempts)
                log_and_progress(wid, rec, done_now, s)
            finally:
                if not pending_released:
                    with work_cond:
                        sched["pending_inflight"] -= 1
                        work_cond.notify_all()

    def reporter():
        while not _auth_bad.is_set() and not _disk_full.is_set() and not all(t is None for t in threads):
            write_progress({"state": "running"})
            flush_excel_deletes()
            time.sleep(5)
        flush_excel_deletes(force=True)
        write_progress({"state": "paused_space" if _disk_full.is_set() else ("stopped" if _auth_bad.is_set() else "finished")})

    threads = [threading.Thread(target=worker, args=(i,), daemon=True) for i in range(args.workers)]
    rep = threading.Thread(target=reporter, daemon=True)
    for t in threads:
        t.start()
    rep.start()
    for t in threads:
        while t.is_alive():
            t.join(timeout=5)
            if not _disk_full.is_set():
                write_progress({"state": "running"})
    final_state = "auth_failed" if _auth_bad.is_set() else ("paused_space" if _disk_full.is_set() else "finished")
    flush_excel_deletes(force=True)
    write_progress({"state": final_state})
    if _auth_bad.is_set():
        log("因认证失效中止，请重新扫码登录后重跑本脚本即可断点续传。")
        sys.exit(3)
    if _disk_full.is_set():
        log("磁盘可用空间不足（低于保留阈值 %.1fGB），已暂停；清理空间后重跑本脚本即可断点续传。" % args.min_free_gb)
        sys.exit(4)
    log("全部完成: done=%d gone=%d failed=%d 本次下载=%.2fGB" % (
        _counters["done"], _counters["gone"], _counters["failed"], _downloaded_bytes[0] / 1e9))


if __name__ == "__main__":
    main()
