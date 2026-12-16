# 本地曲库 P2P 音乐 App 部署指南

三个组件：

| 组件 | 位置 | 运行位置 | 作用 |
| --- | --- | --- | --- |
| `music-server` | `../music-server` | 腾讯云 `123.207.233.249` | 登录鉴权、曲库目录、连接会话、WebSocket 信令、TURN 临时凭据 |
| `coturn` | 腾讯云同机 | 腾讯云 `123.207.233.249` | STUN 探测公网映射 + 打洞失败时的 TURN 中继兜底 |
| `music-agent` | `../music-agent` | 本地曲库机器（家里/办公室电脑） | 扫描 `downloads/`、本地 Range 服务、主动连云端、WebRTC P2P 传输音频 |
| `music-app` | `../music-app` | Android / iOS / Windows / Web | 登录、浏览、请求会话、打洞直连播放 |

成功打洞后，音频经 WebRTC DataChannel 直接在手机/电脑与本地 `music-agent` 之间传输，不经过腾讯云；只有信令（及必要时 TURN 中继）经过云端。

---

## 1. 腾讯云安全组 / 防火墙端口

| 端口 | 协议 | 用途 |
| --- | --- | --- |
| 22 | TCP | SSH 管理 |
| 80 / 443 / 8443 | TCP | 控制面 HTTPS/WSS（中国大陆域名走 80/443 需 ICP 备案；开发期可用 IP+高位端口，如 `:8443` 自签证书） |
| 3478 | UDP + TCP | coturn STUN/TURN |
| 5349 | TCP | coturn TURN over TLS（turns） |
| 49160-49200 | UDP | coturn 中继端口段（与 `turnserver.conf` 的 min-port/max-port 保持一致） |

`music-server` 的 8080 端口若由 Nginx/Caddy 反代则无需对公网开放；`music-agent` 只主动出站，不需要公网入站端口。

---

## 2. 部署 music-server + coturn（腾讯云）

### 2.1 生成密钥

```bash
# 生成以下三组随机密钥并分别填入配置
openssl rand -hex 32   # jwt_secret
openssl rand -hex 24   # agents[0].token
openssl rand -hex 24   # turn.shared_secret（同时写入 coturn static-auth-secret）
```

### 2.2 方式 A：systemd 常驻（推荐）

在本地/服务器编译 Linux 二进制（Go 1.23+）：

```bash
cd music-server && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o bin/music-server ./cmd/music-server
```

上传并安装：

```bash
# 在腾讯云服务器上执行
sudo useradd --system --home /opt/music-server --shell /usr/sbin/nologin music || true
sudo mkdir -p /opt/music-server /etc/music-server /var/lib/music-server
sudo cp music-server /opt/music-server/music-server
sudo cp ../deploy/config/music-server.prod.example.yaml /etc/music-server/config.yaml
sudo cp ../deploy/systemd/music-server.service /etc/systemd/system/music-server.service
sudo nano /etc/music-server/config.yaml          # 修改所有密钥；db_path 保持 /var/lib/music-server/catalog.db
sudo chown -R music:music /opt/music-server /var/lib/music-server /etc/music-server
sudo systemctl daemon-reload
sudo systemctl enable --now music-server
sudo systemctl status music-server
curl -s http://127.0.0.1:8080/healthz
```

安装 coturn：

```bash
sudo apt-get update && sudo apt-get install -y coturn
sudo cp ../deploy/coturn/turnserver.conf /etc/turnserver.conf
sudo nano /etc/turnserver.conf                  # 修改 static-auth-secret / realm / 证书路径
# 若暂未配置 TLS 证书，可先注释掉 cert/pkey 两行，仅使用 3478 udp/tcp
sudo sed -i 's/^#TURNSERVER_ENABLED=1/TURNSERVER_ENABLED=1/' /etc/default/coturn 2>/dev/null || true
sudo systemctl enable --now coturn
sudo systemctl status coturn
```

TLS 证书（供 HTTPS 与 `turns:5349` 使用）：

```bash
# 方案 1：域名已备案并由 DNS 解析到服务器 → Let's Encrypt
sudo apt-get install -y certbot
sudo certbot certonly --standalone -d music.example.com
# 证书位于 /etc/letsencrypt/live/music.example.com/{fullchain,privkey}.pem
# 复制到 /etc/coturn/certs/（coturn 以 turnserver 用户运行，需可读权限）并配置续期钩子
```

如果没有证书，可临时用自签证书（浏览器/Android 需手动信任；Web 端 Service Worker 要求安全上下文，仅供开发期使用）：

```bash
sudo mkdir -p /etc/coturn/certs
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout /etc/coturn/certs/privkey.pem -out /etc/coturn/certs/fullchain.pem \
  -subj "/CN=123.207.233.249"
sudo chown -R turnserver:turnserver /etc/coturn/certs 2>/dev/null || true
```

#### HTTPS 反代（Nginx 示例，见 `deploy/nginx/music.conf`）

```bash
sudo cp ../deploy/nginx/music.conf /etc/nginx/sites-available/music
sudo ln -sf /etc/nginx/sites-available/music /etc/nginx/sites-enabled/music
sudo nginx -t && sudo systemctl reload nginx
```

反代时 `music-server` 只需监听 `127.0.0.1:8080`（把 `config.yaml` 的 `listen` 改为 `"127.0.0.1:8080"`）。也可以不用反代，改为直接启用 `music-server` 的 `tls_cert` / `tls_key` 并监听 `:8443`。

### 2.3 方式 B：docker compose

```bash
cd deploy
cp config/music-server.prod.example.yaml config/music-server.yaml   # 修改密钥，注意 db_path 用相对容器内路径
cp coturn/turnserver.conf coturn/turnserver.conf                    # 已在位，修改 static-auth-secret 等
# music-server.yaml 中 db_path 改为 /var/lib/music-server/catalog.db（compose 已挂载该卷）
mkdir -p coturn/certs && sudo cp /etc/letsencrypt/live/music.example.com/*.pem coturn/certs/
cd docker
docker compose up -d --build
docker compose logs -f music-server
```

> coturn 使用 `network_mode: host`，以便直接使用 3478/5349/49160-49200 端口并正确写入 `external-ip`。
> 若 `external-ip` 检测异常（腾讯云公网 IP 通常为 NAT 映射），保持 `external-ip=123.207.233.249`；若服务器有多网卡，可写成 `external-ip=公网IP/内网IP`。

### 2.4 验证

```bash
curl -s https://music.example.com/healthz
curl -s -X POST https://music.example.com/api/v1/auth/login \
  -H 'Content-Type: application/json' \
  -d '{"username":"admin","password":"你的强密码"}'
# 返回 { "token": "...", ... } 即成功
```

---

## 3. 部署 music-agent（本地曲库机器）

```bash
cd music-agent
go build -o bin/music-agent ./cmd/music-agent
```

配置文件复制 `deploy/config/music-agent.prod.example.yaml` 到 `/etc/music-agent/config.yaml`，修改：

- `server_url`：`https://music.example.com`（开发期可用 `http://123.207.233.249:8443`）
- `agent_id` / `agent_token`：与 `music-server` 的 `agents` 保持一致
- `library_dir`：曲库下载目录（如 `/home/zhangzhao/音乐/downloads`）
- `excel_path`：`52ape全部音乐列表.xlsx` 路径（可选）
- `db_path`：`/var/lib/music-agent/library.db`

以 systemd 常驻（本机即可，不必放到腾讯云）：

```bash
sudo useradd --system --home /opt/music-agent --shell /usr/sbin/nologin music || true
sudo mkdir -p /opt/music-agent /etc/music-agent /var/lib/music-agent
sudo cp music-agent /opt/music-agent/music-agent
sudo cp config.yaml /etc/music-agent/config.yaml
sudo cp ../deploy/systemd/music-agent.service /etc/systemd/system/music-agent.service
sudo chown -R music:music /opt/music-agent /var/lib/music-agent /etc/music-agent
# 确保运行用户 music 对 library_dir 有读取权限
sudo systemctl daemon-reload && sudo systemctl enable --now music-agent
journalctl -u music-agent -f
```

看到以下日志即正常：

```
library: loaded 61141 excel metadata rows
scan (initial): +... total=... version=...
peer: connected to signaling server ws://.../ws/signal
signal registered
catalog full sync ok: tracks=...
```

本地调试（直接跑二进制）：

```bash
./bin/music-agent -config config.yaml
curl -s http://127.0.0.1:8088/healthz
# 从 data/library.db 查一个 track id 后验证 Range
curl -i -H 'Range: bytes=0-1023' http://127.0.0.1:8088/stream/<track_id>
```

---

## 4. 构建与运行客户端 music-app

Flutter 3.50+，中国网络建议设置镜像：

```bash
export PUB_HOSTED_URL=https://pub.flutter-io.cn
export FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn
export PATH="/home/zhangzhao/音乐/.tools/flutter/bin:$PATH"

cd music-app
flutter pub get
flutter analyze
flutter test
```

### Web 端（MVP 验证）

```bash
flutter build web --release
# 开发期本地静态服务（localhost 视为安全上下文，Service Worker 可用）
cd build/web && python3 -m http.server 5000
```

浏览器打开 `http://127.0.0.1:5000`：

1. 服务器地址填 `http://127.0.0.1:8080`（本地开发 server）或 `https://music.example.com`；
2. 用 `music-server` 配置的用户登录；
3. 顶部连接状态变为「P2P 直连」后点击任意曲目播放、拖动进度；
4. 正式部署 Web 端必须通过 HTTPS 访问（Service Worker 要求 HTTPS，`localhost` 例外）。

> `web/stream_sw.js` 拦截 `/stream/{id}`，`web/stream_bridge.js` 负责页面与 Service Worker 的消息桥；构建产物会随 `web/` 一起拷贝到 `build/web/`。请勿同时注册 Flutter 默认的 `flutter_service_worker.js`（同 scope 会冲突），本项目 `web/index.html` 已移除该注册。

### Android

```bash
flutter build apk --release
# 产物：build/app/outputs/flutter-apk/app-release.apk
```

Manifest 已配置 `INTERNET` 与开发期 `usesCleartextTraffic`（正式环境请改为 HTTPS 并关闭明文）。播放地址为 App 内 `http://127.0.0.1:{随机端口}/stream/{id}` 回环代理。

### Windows / iOS

```bash
flutter build windows --release   # 在 Windows 上执行
flutter build ios --release       # 在 macOS 上执行（需 Xcode 签名）
```

iOS `Info.plist` 已开启 `UIBackgroundModes: audio` 与开发期 ATS 例外；Windows 直接运行 `build\windows\x64\runner\Release\music_app.exe`。

---

## 5. 端到端联调检查清单

1. `music-server` 启动并 `curl /healthz` 正常；
2. `music-agent` 启动日志出现 `catalog full sync ok`，`GET /api/v1/agents` 显示 `online: true`；
3. 登录客户端后顶部出现「P2P 直连」（无 TURN 时走 host/srflx 候选直连；配置 TURN 后若走中继则显示「中继」）；
4. 点击曲目开始播放，首播延迟应 < 1s（局域网/同省），拖动进度条可 seek；
5. 断开 `music-agent`：客户端状态变为「重连中」，重启 `music-agent` 后自动恢复；
6. 4G 手机 + 家庭宽带测试打洞；若双方对称 NAT 则回退 TURN（确认 `music-server` 配置 `turn.enabled: true`、coturn 3478/49160-49200 已放行）；
7. 下载脚本新增歌曲后 2 秒内 `music-agent` 日志出现 `scan (watch): +1` / `catalog delta sync ok`，客户端刷新即可见。

快速 API 冒烟测试脚本：`deploy/scripts/smoke-api.sh`。

---

## 6. 常见问题

| 现象 | 排查 |
| --- | --- |
| 登录提示无法连接 | 检查 `server_url` 协议/端口、证书是否受信任、安全组端口 |
| 状态「未连接」/ agent_offline | `music-agent` 是否运行、`server_url`/`agent_token` 是否正确、服务器 8080 是否可访问 |
| 一直「连接中」后超时 | 本机与云端的 UDP 出站是否被拦截；尝试启用 TURN；确认 agent 与 app 的 ICE 服务器配置一致 |
| Web 端播放报错 / 请求 502 | 必须通过 `localhost` 或 HTTPS 访问以启用 Service Worker；查看浏览器 Application → Service Workers 与 Console |
| 无法拖动进度 | 检查本地 Range 代理是否返回 206 与 `Content-Range`；FLAC/MP3 均支持 Range |
| TURN 中继不通 | coturn `external-ip`、relay 端口段安全组、`static-auth-secret` 与 `turn.shared_secret` 一致；`turnserver.conf` 的 `denied-peer-ip` 在局域网测试时可临时注释 |
| 腾讯云域名 80/443 被拦截 | 中国大陆服务器域名需 ICP 备案；开发期可用 IP + 高位端口（如 8443）或自签证书 |

## 7. 安全建议

- 替换所有示例密钥与默认账号密码，`config.yaml` 权限设为 `600`；
- `music-agent` 默认只提供 `/stream/{id}` 只读接口且不暴露目录，会话 token 短时效（默认 600s）并绑定设备/用户；
- TURN 使用 `use-auth-secret` 动态凭据（`shared_secret` 不落客户端），可在 coturn 中设置 `max-bps` / `total-quota` 限制中继流量；
- 生产环境关闭 `music-server` 的明文端口，客户端与 agent 全部走 HTTPS/WSS。
