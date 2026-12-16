#!/bin/bash
# 定期从 tencent / dr 拉取抓取进度，合并生成本地 Excel，直到全部完成
SSH_KEY=/home/zhangzhao/.ssh/id_rsa
LOG=/tmp/sync_watcher.log
cd /home/zhangzhao/音乐 || exit 1

while true; do
    # 拉取 tencent 进度
    timeout 30 ssh -q -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no \
        -o ConnectTimeout=8 ubuntu@123.207.233.249 \
        'cat /tmp/52ape_links_tencent.jsonl 2>/dev/null' > /tmp/52ape_links_tencent.jsonl.tmp 2>/dev/null \
        && [ -s /tmp/52ape_links_tencent.jsonl.tmp ] \
        && mv /tmp/52ape_links_tencent.jsonl.tmp /tmp/52ape_links_tencent.jsonl

    # 拉取 dr-remote 进度
    timeout 35 ssh -q -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no \
        -o ConnectTimeout=8 -o ProxyJump=cloud@desk-ssh.srv.deeproute.cn:80 \
        zhaozhang@10.244.117.107 \
        'cat /tmp/52ape_links_dr.jsonl 2>/dev/null' > /tmp/52ape_links_dr.jsonl.tmp 2>/dev/null \
        && [ -s /tmp/52ape_links_dr.jsonl.tmp ] \
        && mv /tmp/52ape_links_dr.jsonl.tmp /tmp/52ape_links_dr.jsonl

    # 生成汇总 Excel
    python3 /home/zhangzhao/音乐/make_excel.py >> "$LOG" 2>&1

    # 统计剩余
    remaining=$(python3 - <<'EOF'
import json, os
meta = set()
for line in open('/tmp/52ape_meta.jsonl', encoding='utf-8'):
    if line.strip():
        meta.add(str(json.loads(line)['id']))
ok = set()
for p in ['/tmp/52ape_links.jsonl', '/tmp/52ape_links_local.jsonl',
          '/tmp/52ape_links_tencent.jsonl', '/tmp/52ape_links_dr.jsonl']:
    if os.path.exists(p):
        for line in open(p, encoding='utf-8', errors='ignore'):
            if line.strip():
                try:
                    r = json.loads(line)
                    if r.get('status') == '成功':
                        ok.add(str(r['id']))
                except Exception:
                    pass
print(len(meta - ok))
EOF
)
    echo "$(date '+%F %T') remaining=$remaining" >> "$LOG"
    if [ "$remaining" = "0" ]; then
        python3 /home/zhangzhao/音乐/make_excel.py >> "$LOG" 2>&1
        echo "$(date '+%F %T') ALL_DONE" >> "$LOG"
        break
    fi
    sleep 180
done
