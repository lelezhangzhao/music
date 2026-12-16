#!/usr/bin/env bash
# API 冒烟测试：登录 → 查看 agent → 查询曲库 → 创建连接会话
# 用法：./smoke-api.sh [base_url] [username] [password]
set -euo pipefail

BASE_URL="${1:-http://127.0.0.1:8080}"
USERNAME="${2:-admin}"
PASSWORD="${3:-local-dev-password}"

echo "==> healthz: $BASE_URL"
curl -fsS "$BASE_URL/healthz"
echo

echo "==> login as $USERNAME"
LOGIN_RESP="$(curl -fsS -X POST "$BASE_URL/api/v1/auth/login" \
  -H 'Content-Type: application/json' \
  -d "{\"username\":\"$USERNAME\",\"password\":\"$PASSWORD\"}")"
TOKEN="$(printf '%s' "$LOGIN_RESP" | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')"
echo "token length: ${#TOKEN}"

echo "==> agents"
curl -fsS "$BASE_URL/api/v1/agents" -H "Authorization: Bearer $TOKEN"
echo

echo "==> tracks (limit=2)"
TRACKS_RESP="$(curl -fsS "$BASE_URL/api/v1/library/tracks?limit=2" -H "Authorization: Bearer $TOKEN")"
printf '%s\n' "$TRACKS_RESP" | python3 -m json.tool | head -40
TRACK_ID="$(printf '%s' "$TRACKS_RESP" | python3 -c 'import json,sys; t=json.load(sys.stdin)["tracks"]; print(t[0]["id"] if t else "")')"
echo "sample track: $TRACK_ID"

echo "==> create connect session"
SESSION_RESP="$(curl -fsS -X POST "$BASE_URL/api/v1/connect/session" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{}')"
printf '%s\n' "$SESSION_RESP" | python3 -m json.tool

echo "==> done"
