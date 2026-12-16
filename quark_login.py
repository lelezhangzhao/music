#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""夸克网盘扫码登录（自动刷新二维码）：
持续生成二维码图片到 quark_login_qr.png（约每 2-3 分钟自动换新码并轮询），
扫码确认成功后保存完整 Cookie 到 .quark_cookie。
"""
import json
import os
import sys
import time
import uuid

import requests

WORKDIR = os.path.dirname(os.path.abspath(__file__))
QR_PNG = os.path.join(WORKDIR, "quark_login_qr.png")
COOKIE_FILE = os.path.join(WORKDIR, ".quark_cookie")
STATUS_FILE = "/tmp/quark_login_status.json"
LOG = "/tmp/quark_login.log"
UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"

sys.path.insert(0, "/tmp/qrlib")


def log(msg):
    line = "[%s] %s" % (time.strftime("%F %T"), msg)
    print(line, flush=True)
    with open(LOG, "a", encoding="utf-8") as f:
        f.write(line + "\n")


def write_status(status, extra=None):
    data = {"status": status, "time": time.strftime("%F %T"), "qr_png": QR_PNG}
    if extra:
        data.update(extra)
    with open(STATUS_FILE + ".tmp", "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False)
    os.replace(STATUS_FILE + ".tmp", STATUS_FILE)


def fetch_qr():
    s = requests.Session()
    s.headers.update({
        "User-Agent": UA,
        "Accept": "application/json, text/plain, */*",
        "Referer": "https://pan.quark.cn/",
    })
    r = s.get("https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin",
              params={"client_id": "532", "v": "1.2", "request_id": str(uuid.uuid4())}, timeout=15)
    data = r.json()
    if data.get("status") != 2000000:
        raise RuntimeError("获取二维码 token 失败: %s" % data)
    token = data["data"]["members"]["token"]
    qr_url = ("https://su.quark.cn/4_eMHBJ?token=%s&client_id=532&ssb=weblogin&uc_param_str="
              "&uc_biz_str=S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0" % token)
    return s, token, qr_url


def save_qr_image(qr_url):
    tmp = QR_PNG + ".tmp.png"
    try:
        import segno
        q = segno.make(qr_url, error="m")
        q.save(tmp, scale=10, border=4)
        os.replace(tmp, QR_PNG)
        return True
    except Exception as e:
        log("本地生成二维码失败: %s" % e)
    try:
        r = requests.get("https://api.qrserver.com/v1/create-qr-code/",
                         params={"size": "360x360", "data": qr_url}, timeout=20)
        if r.status_code == 200 and r.content[:4] == b"\x89PNG":
            with open(tmp, "wb") as f:
                f.write(r.content)
            os.replace(tmp, QR_PNG)
            return True
    except Exception as e:
        log("外部二维码接口失败: %s" % e)
    return False


def try_exchange_cookie(ticket):
    ps = requests.Session()
    ps.headers.update({"User-Agent": UA, "Referer": "https://pan.quark.cn/"})
    rr = ps.get("https://pan.quark.cn/account/info", params={"st": ticket, "lw": "scan"}, timeout=15)
    log("account/info: %s %s" % (rr.status_code, rr.text[:100]))
    cookies = []
    for c in ps.cookies:
        if "quark.cn" in (c.domain or ""):
            cookies.append("%s=%s" % (c.name, c.value))
    cookie_str = "; ".join(cookies)
    if not cookie_str:
        log("未获取到 Cookie")
        return False
    vs = requests.Session()
    vs.headers.update({
        "User-Agent": UA,
        "Cookie": cookie_str,
        "Referer": "https://pan.quark.cn/",
        "Origin": "https://pan.quark.cn",
    })
    vr = vs.get("https://drive-pc.quark.cn/1/clouddrive/member"
                 "?pr=ucpro&fr=pc&fetch_identity=true", timeout=15).json()
    if vr.get("code") != 0:
        log("Cookie 验证失败: %s" % str(vr)[:200])
        return False
    d = vr.get("data", {})
    log("登录验证成功: nick=%s member_type=%s total=%.2fTB used=%.2fGB"
        % (d.get("nickname"), d.get("member_type"),
           (d.get("total_capacity") or 0) / 1e12, (d.get("use_capacity") or 0) / 1e9))
    with open(COOKIE_FILE, "w", encoding="utf-8") as f:
        f.write(cookie_str)
    os.chmod(COOKIE_FILE, 0o600)
    log("Cookie 已保存: %s" % COOKIE_FILE)
    return True


def run_cycle(max_total=1800):
    """一个二维码生命周期；返回 True 表示登录成功，False 表示本码过期需要刷新"""
    s, token, qr_url = fetch_qr()
    ok_img = save_qr_image(qr_url)
    write_status("waiting", {"token": token, "qr_url": qr_url, "qr_ok": ok_img})
    log("已生成新二维码 token=%s image=%s" % (token, ok_img))
    start = time.time()
    last_note = 0
    while time.time() - start < 240 and time.time() < max_total:
        try:
            r = s.get("https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken",
                      params={"client_id": "532", "v": "1.2", "token": token,
                              "request_id": str(uuid.uuid4())}, timeout=15)
            j = r.json()
            st = j.get("status")
            if st == 2000000 and j.get("message") == "ok" and j.get("data", {}).get("members", {}).get("service_ticket"):
                ticket = j["data"]["members"]["service_ticket"]
                log("扫码成功，换取 Cookie...")
                if try_exchange_cookie(ticket):
                    write_status("ok")
                    return True
                return False
            if st == 50004002 or st == 50004003 or st == 50004004:
                log("二维码已被使用/过期(%s)，自动刷新" % st)
                return False
            if st != 50004001:
                # 例如已扫码待确认等状态
                if time.time() - last_note > 8:
                    last_note = time.time()
                    log("等待确认... status=%s msg=%s" % (st, j.get("message")))
        except Exception as e:
            log("轮询异常: %s" % e)
        time.sleep(1.2)
    return False


def main():
    if os.path.exists(LOG):
        os.remove(LOG)
    deadline = time.time() + 1800
    while time.time() < deadline:
        try:
            if run_cycle(deadline):
                log("LOGIN_OK")
                return
        except Exception as e:
            log("刷新二维码异常: %s" % e)
            time.sleep(2)
    write_status("timeout")
    log("LOGIN_TIMEOUT")


if __name__ == "__main__":
    main()
