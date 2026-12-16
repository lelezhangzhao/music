#!/usr/bin/env bash
# 在腾讯云服务器上执行：安装 music-server、coturn、nginx 配置与 Web 静态文件
set -euo pipefail

id music >/dev/null 2>&1 || useradd --system --no-create-home --home-dir /opt/music-server --shell /usr/sbin/nologin music

# ---- music-server ----
install -d -m 755 -o root -g root /opt/music-server
install -m 755 -o root -g root /tmp/music-deploy/music-server /opt/music-server/music-server
install -d -m 750 -o root -g music /etc/music-server
install -m 640 -o root -g music /tmp/music-deploy/music-server.yaml /etc/music-server/config.yaml
install -d -m 750 -o music -g music /var/lib/music-server
install -m 644 -o root -g root /tmp/music-deploy/music-server.service /etc/systemd/system/music-server.service

# ---- Web 静态文件 ----
install -d -m 755 -o root -g root /var/www/music
rm -rf /var/www/music/*
tar -xzf /tmp/music-deploy/music-web.tar.gz -C /var/www/music
chown -R root:root /var/www/music

# ---- coturn ----
install -d -m 750 -o turnserver -g turnserver /etc/coturn/certs
install -m 640 -o turnserver -g turnserver /etc/letsencrypt/live/stock-market-ip/fullchain.pem /etc/coturn/certs/fullchain.pem
install -m 640 -o turnserver -g turnserver /etc/letsencrypt/live/stock-market-ip/privkey.pem /etc/coturn/certs/privkey.pem
install -m 640 -o root -g turnserver /tmp/music-deploy/turnserver.conf /etc/turnserver.conf
runuser -u turnserver -- test -r /etc/coturn/certs/privkey.pem && echo "cert-readable-ok"

# certbot 续期后同步证书给 coturn
install -m 755 -o root -g root /tmp/music-deploy/10-coturn-cert.sh /etc/letsencrypt/renewal-hooks/deploy/10-coturn-cert.sh

# 允许 coturn 服务启动
sed -i 's/^#*TURNSERVER_ENABLED=.*/TURNSERVER_ENABLED=1/' /etc/default/coturn
grep -q '^TURNSERVER_ENABLED=1' /etc/default/coturn || echo 'TURNSERVER_ENABLED=1' >> /etc/default/coturn

# ---- nginx ----
install -m 644 -o root -g root /tmp/music-deploy/00-music-map.conf /etc/nginx/conf.d/00-music-map.conf

if [ ! -f /root/stock-mobile.conf.bak ]; then
  cp /etc/nginx/conf.d/stock-mobile.conf /root/stock-mobile.conf.bak
fi
python3 - <<'PY'
from pathlib import Path
p = Path('/etc/nginx/conf.d/stock-mobile.conf')
s = p.read_text()
if '/music-api/' in s:
    print('nginx already patched')
else:
    snippet = Path('/tmp/music-deploy/nginx-music-locations.conf').read_text()
    marker = '    location / { return 404; }'
    idx = s.rfind(marker)
    assert idx != -1, 'marker not found'
    p.write_text(s[:idx] + snippet + '\n' + s[idx:])
    print('nginx patched')
PY

nginx -t
systemctl daemon-reload
systemctl enable --now music-server.service coturn.service
systemctl reload nginx

sleep 1
systemctl is-active music-server coturn nginx
echo '--- listening ---'
ss -lntup | grep -E ':8080|:3478|:5349' || true
echo '--- health via nginx ---'
curl -fsS http://127.0.0.1:8080/healthz; echo
RESOLVE='123.207.233.249:443:127.0.0.1'
curl -fsS --resolve "$RESOLVE" https://123.207.233.249/music-api/healthz; echo
echo '--- web via nginx ---'
curl -fsS --resolve "$RESOLVE" -o /dev/null -w 'web-index:%{http_code}\n' https://123.207.233.249/music/
curl -fsS --resolve "$RESOLVE" -o /dev/null -w 'sw:%{http_code}\n' https://123.207.233.249/stream_sw.js
curl -fsSI --resolve "$RESOLVE" https://123.207.233.249/stream_sw.js | grep -i 'service-worker-allowed\|content-type'
