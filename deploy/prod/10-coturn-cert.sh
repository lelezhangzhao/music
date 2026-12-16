#!/bin/sh
# certbot deploy hook: 同步 Let's Encrypt IP 证书给 coturn 并重启
set -e
SRC=/etc/letsencrypt/live/stock-market-ip
DST=/etc/coturn/certs
if [ ! -f "$SRC/fullchain.pem" ] || [ ! -f "$SRC/privkey.pem" ]; then
  exit 0
fi
install -d -m 750 -o turnserver -g turnserver "$DST"
cp "$SRC/fullchain.pem" "$DST/fullchain.pem"
cp "$SRC/privkey.pem" "$DST/privkey.pem"
chown -R turnserver:turnserver "$DST"
chmod 640 "$DST/fullchain.pem" "$DST/privkey.pem"
systemctl try-restart coturn.service || true
