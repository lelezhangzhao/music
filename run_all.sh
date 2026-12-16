#!/bin/bash
# 等待当前抓取进程结束后，循环补抓失败项，全部完成后自动生成 Excel
LOG=/tmp/52ape_links2.log
FINAL_LOG=/tmp/52ape_final.log
cd /home/zhangzhao/音乐 || exit 1

# 1) 等待当前进程 2800737 结束
while kill -0 2800737 2>/dev/null; do
    sleep 60
done

# 2) 循环补抓，直到没有待抓取项
while true; do
    python3 -u /home/zhangzhao/音乐/scrape_links.py 2 >> "$LOG" 2>&1
    remaining=$(python3 - <<'EOF'
import json, os
meta = set()
p = "/tmp/52ape_meta.jsonl"
if os.path.exists(p):
    for line in open(p, encoding="utf-8"):
        if line.strip():
            meta.add(json.loads(line)["id"])
ok = set()
p = "/tmp/52ape_links.jsonl"
if os.path.exists(p):
    for line in open(p, encoding="utf-8"):
        if line.strip():
            try:
                r = json.loads(line)
                if r.get("status") == "成功":
                    ok.add(r["id"])
            except Exception:
                pass
print(len(meta - ok))
EOF
)
    echo "$(date '+%F %T') remaining=$remaining" >> "$FINAL_LOG"
    if [ "$remaining" = "0" ]; then
        break
    fi
    sleep 60
done

# 3) 生成最终 Excel，并再定期刷新一次以防遗漏
python3 /home/zhangzhao/音乐/make_excel.py >> "$FINAL_LOG" 2>&1
echo "$(date '+%F %T') DONE" >> "$FINAL_LOG"
