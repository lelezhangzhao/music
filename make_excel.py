#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""阶段3：合并元数据与网盘链接，生成 Excel (.xlsx，纯标准库实现)。"""
import fcntl
import json
import os
import re
import xml.etree.ElementTree as ET
import zipfile

META = "/tmp/52ape_meta.jsonl"
LINKS_FILES = [
    "/tmp/52ape_links.jsonl",
    "/tmp/52ape_links_local.jsonl",
    "/tmp/52ape_links_tencent.jsonl",
    "/tmp/52ape_links_dr.jsonl",
]
SITEMAP_IDS = "/tmp/52ape_sitemap_ids.txt"
OUT = "/home/zhangzhao/音乐/52ape全部音乐列表.xlsx"

COLS = [
    ("ID", 8),
    ("标题", 55),
    ("歌手", 22),
    ("格式", 8),
    ("语种", 10),
    ("分类", 12),
    ("更新时间", 12),
    ("网盘", 10),
    ("网盘链接", 40),
    ("提取码", 12),
    ("详情页链接", 38),
    ("状态", 8),
]

ILLEGAL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f]")

EXCEL_LOCK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "logs", "excel.lock")
NS = {"m": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}


class excel_lock:
    """跨进程 Excel 写入互斥锁（logs/excel.lock），下载器与 watcher 共用。"""

    def __enter__(self):
        os.makedirs(os.path.dirname(EXCEL_LOCK), exist_ok=True)
        self._f = open(EXCEL_LOCK, "a+")
        fcntl.flock(self._f.fileno(), fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc):
        try:
            fcntl.flock(self._f.fileno(), fcntl.LOCK_UN)
        finally:
            self._f.close()


def read_xlsx_rows(path):
    """读取 xlsx 数据行（第 1 行为表头），返回 {id: [12列值]}。"""
    if not os.path.exists(path):
        return {}
    z = zipfile.ZipFile(path)
    try:
        root = ET.fromstring(z.read("xl/worksheets/sheet1.xml"))
    finally:
        z.close()
    ncols = len(COLS)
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


def delete_xlsx_rows(path, ids):
    """删除 xlsx 中指定 ID 的行（加锁并原子替换），返回实际删除的行数。"""
    ids = set(str(x).strip() for x in ids if str(x).strip())
    if not ids:
        return 0
    with excel_lock():
        rows = read_xlsx_rows(path)
        removed = 0
        for rid in ids:
            if rid in rows:
                del rows[rid]
                removed += 1
        if removed:
            ordered = sorted(rows.values(), key=lambda r: int(r[0]) if str(r[0]).isdigit() else 0, reverse=True)
            tmp = path + ".tmp"
            write_xlsx(ordered, tmp)
            os.replace(tmp, path)
        return removed


def xml_escape(s):
    s = ILLEGAL_RE.sub("", str(s))
    if len(s) > 32000:
        s = s[:32000]
    return (s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
             .replace('"', "&quot;"))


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


def load_meta():
    meta = {}
    if os.path.exists(META):
        with open(META, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    r = json.loads(line)
                    meta[r["id"]] = r
    return meta


def load_links():
    links = {}
    for path in LINKS_FILES:
        if not os.path.exists(path):
            continue
        with open(path, encoding="utf-8", errors="ignore") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    r = json.loads(line)
                    rid = str(r["id"])
                    old = links.get(rid)
                    # 成功记录优先保留，避免后续失败覆盖成功
                    if old and old.get("status") == "成功" and r.get("status") != "成功":
                        continue
                    links[rid] = r
                except Exception:
                    pass
    return links


def col_letter(idx):
    s = ""
    while idx > 0:
        idx, rem = divmod(idx - 1, 26)
        s = chr(65 + rem) + s
    return s


def build_rows(meta, links, sitemap_ids):
    all_ids = set(meta.keys()) | set(links.keys()) | set(sitemap_ids)
    rows = []
    for rid in sorted(all_ids, key=lambda x: int(x), reverse=True):
        m = meta.get(rid, {})
        l = links.get(rid, {})
        url = l.get("url", "")
        status = l.get("status", "未获取")
        ext_code = l.get("code", "") or ""
        if status == "成功" and url and not ext_code:
            ext_code = "无"
        netdisk = m.get("网盘") or netdisk_name(url)
        rows.append([
            rid,
            m.get("标题", ""),
            m.get("歌手", ""),
            m.get("格式", ""),
            m.get("语种", ""),
            m.get("分类", "").strip(),
            m.get("更新时间", ""),
            netdisk,
            url,
            ext_code,
            f"https://www.52ape.com/d/{rid}.html",
            status,
        ])
    return rows


def write_xlsx(rows, path):
    content_types = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
<Default Extension="xml" ContentType="application/xml"/>
<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
</Types>'''
    rels = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>'''
    workbook = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
<sheets><sheet name="全部音乐" sheetId="1" r:id="rId1"/></sheets>
</workbook>'''
    workbook_rels = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>'''
    styles = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts>
<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>
<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
<cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/></cellXfs>
<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>'''

    cols_xml = "".join(
        f'<col min="{i}" max="{i}" width="{w}" customWidth="1"/>'
        for i, (_, w) in enumerate(COLS, start=1)
    )
    sheet = ['<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',
             '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">',
             '<sheetViews><sheetView workbookViewId="0">'
             '<pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>'
             '</sheetView></sheetViews>',
             f'<cols>{cols_xml}</cols>',
             '<sheetData>']
    # 表头
    header_cells = "".join(
        f'<c r="{col_letter(i)}1" s="1" t="inlineStr"><is><t>{xml_escape(name)}</t></is></c>'
        for i, (name, _) in enumerate(COLS, start=1)
    )
    sheet.append(f'<row r="1">{header_cells}</row>')
    for r_idx, row in enumerate(rows, start=2):
        cells = []
        for c_idx, val in enumerate(row, start=1):
            ref = f"{col_letter(c_idx)}{r_idx}"
            if c_idx == 1 and str(val).isdigit():
                cells.append(f'<c r="{ref}" t="n"><v>{val}</v></c>')
            else:
                cells.append(f'<c r="{ref}" t="inlineStr"><is><t xml:space="preserve">{xml_escape(val)}</t></is></c>')
        sheet.append(f'<row r="{r_idx}">{"".join(cells)}</row>')
    sheet.append("</sheetData>")
    sheet.append('<autoFilter ref="A1:%s%d"/>' % (col_letter(len(COLS)), max(1, len(rows) + 1)))
    sheet.append("</worksheet>")
    sheet_xml = "".join(sheet)

    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("[Content_Types].xml", content_types)
        z.writestr("_rels/.rels", rels)
        z.writestr("xl/workbook.xml", workbook)
        z.writestr("xl/_rels/workbook.xml.rels", workbook_rels)
        z.writestr("xl/styles.xml", styles)
        z.writestr("xl/worksheets/sheet1.xml", sheet_xml)


def main():
    meta = load_meta()
    links = load_links()
    sitemap_ids = []
    if os.path.exists(SITEMAP_IDS):
        with open(SITEMAP_IDS, encoding="utf-8") as f:
            sitemap_ids = [x.strip() for x in f if x.strip()]
    rows = build_rows(meta, links, sitemap_ids)
    write_xlsx(rows, OUT)
    ok = sum(1 for r in rows if r[-1] == "成功")
    print(f"已生成 {OUT}：共 {len(rows)} 条，其中已获取链接 {ok} 条")


if __name__ == "__main__":
    main()
