#!/usr/bin/env bash
# 发布新版 Android APK 到腾讯云服务器（热更新）。
#
# 用法：
#   deploy/scripts/publish-apk.sh <apk路径> [选项]
# 选项：
#   --notes "更新说明"          版本说明（省略时读取 music-app/assets/release_notes.json 中对应 versionCode 的说明；缺失则报错）
#   --mandatory                 强制更新标记
#   --min-supported <code>      低于该 versionCode 的客户端只能下载全量包（默认 1）
#   --keep <n>                  保留最近多少个旧版本用于直出差分补丁（默认 3）
#   --seed <apk路径>            首次建立补丁基线：先把历史版本 APK 放入服务端发布目录
#
# 环境变量：
#   MUSIC_DEPLOY_HOST   默认 ubuntu@123.207.233.249
#   ANDROID_SDK_ROOT    默认 /home/zhangzhao/music-tools/android-sdk
#
# 脚本会校验 APK 的 versionCode/versionName/包名/签名，上传到服务器后调用
# apkrelease 生成差分补丁并原子更新 latest.json，最后验证线上接口。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
HOST="${MUSIC_DEPLOY_HOST:-ubuntu@123.207.233.249}"
SDK_ROOT="${ANDROID_SDK_ROOT:-/home/zhangzhao/music-tools/android-sdk}"
RELEASE_DIR="/var/lib/music-server/app-releases"
PUBLIC_BASE="${MUSIC_PUBLIC_BASE:-https://123.207.233.249/music-api}"

APK=""
NOTES=""
MANDATORY=0
MIN_SUPPORTED=1
KEEP=3
SEED=""

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --notes) NOTES="${2:-}"; shift 2 ;;
    --mandatory) MANDATORY=1; shift ;;
    --min-supported) MIN_SUPPORTED="${2:-}"; shift 2 ;;
    --keep) KEEP="${2:-}"; shift 2 ;;
    --seed) SEED="${2:-}"; shift 2 ;;
    -h|--help) usage ;;
    -*)
      echo "未知选项：$1" >&2
      usage
      ;;
    *)
      if [[ -z "$APK" ]]; then APK="$1"; else echo "多余参数：$1" >&2; usage; fi
      shift
      ;;
  esac
done

if [[ -z "$APK" || ! -f "$APK" ]]; then
  echo "错误：请提供存在的 APK 文件路径" >&2
  usage
fi

BUILD_TOOLS="$(find "$SDK_ROOT/build-tools" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -1 || true)"
if [[ -z "$BUILD_TOOLS" || ! -x "$BUILD_TOOLS/aapt2" ]]; then
  echo "错误：找不到 aapt2，请设置 ANDROID_SDK_ROOT（当前 $SDK_ROOT）" >&2
  exit 1
fi
AAPT2="$BUILD_TOOLS/aapt2"
APKSIGNER="$BUILD_TOOLS/apksigner"

# 解析 APK 版本信息
BADGING="$("$AAPT2" dump badging "$APK" 2>/dev/null | awk 'NR==1{print}')"
PACKAGE_NAME="$(echo "$BADGING" | sed -nE "s/^package: name='([^']+)'.*/\1/p")"
VERSION_CODE="$(echo "$BADGING" | sed -nE "s/.* versionCode='([^']+)'.*/\1/p")"
VERSION_NAME="$(echo "$BADGING" | sed -nE "s/.* versionName='([^']+)'.*/\1/p")"
if [[ -z "$PACKAGE_NAME" || -z "$VERSION_CODE" || -z "$VERSION_NAME" ]]; then
  echo "错误：无法从 APK 解析包名/版本：$BADGING" >&2
  exit 1
fi
if [[ ! "$VERSION_CODE" =~ ^[0-9]+$ ]]; then
  echo "错误：versionCode 不是数字：$VERSION_CODE" >&2
  exit 1
fi

# 每次更新都必须附带 Release Note：显式 --notes 优先，否则读取安装包内置说明。
trim_notes() {
  printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}
NOTES="$(trim_notes "$NOTES")"
if [[ -z "$NOTES" ]]; then
  NOTES_FILE="$REPO_ROOT/music-app/assets/release_notes.json"
  if [[ -f "$NOTES_FILE" ]]; then
    NOTES="$(python3 - "$NOTES_FILE" "$VERSION_CODE" <<'PY'
import json, sys
path, code = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(path, encoding="utf-8"))
except Exception as exc:
    print(f"读取 {path} 失败: {exc}", file=sys.stderr)
    sys.exit(1)
notes = data.get(code, "") if isinstance(data, dict) else ""
print(notes.strip() if isinstance(notes, str) else "")
PY
)"
    NOTES="$(trim_notes "$NOTES")"
  fi
fi
if [[ -z "$NOTES" ]]; then
  echo "错误：缺少 Release Note。请先在 music-app/assets/release_notes.json 为 versionCode $VERSION_CODE 添加说明，或通过 --notes 传入。" >&2
  exit 1
fi
echo "Release Note: $NOTES"

# 校验签名并提取签名证书 SHA-256
if ! "$APKSIGNER" verify --print-certs "$APK" >/tmp/apksigner-publish.out 2>/tmp/apksigner-publish.err; then
  echo "错误：apksigner 校验失败：" >&2
  cat /tmp/apksigner-publish.err >&2
  exit 1
fi
SIGNER_SHA="$(sed -nE 's/^Signer #1 certificate SHA-256 digest: ([0-9a-fA-F]{64}).*/\1/p' /tmp/apksigner-publish.out | awk 'NR==1{print}' | tr 'A-F' 'a-f')"
if [[ -z "$SIGNER_SHA" ]]; then
  echo "错误：无法读取 APK 签名证书 SHA-256" >&2
  cat /tmp/apksigner-publish.out >&2
  exit 1
fi
APK_SHA="$(sha256sum "$APK" | awk '{print $1}')"
APK_SIZE="$(stat -c%s "$APK")"
echo "APK: $PACKAGE_NAME $VERSION_NAME ($VERSION_CODE), $((APK_SIZE / 1024 / 1024)) MB, sha256=$APK_SHA"
echo "签名 SHA-256: $SIGNER_SHA"

# 构建 Linux/amd64 发布工具
TOOL_LOCAL="$REPO_ROOT/.tools/apkrelease"
mkdir -p "$REPO_ROOT/.tools"
(cd "$REPO_ROOT/music-server" && go build -o "$TOOL_LOCAL" ./cmd/apkrelease)

REMOTE_TMP_APK="/tmp/music-apk-publish-$$.apk"
REMOTE_TMP_TOOL="/tmp/music-apkrelease-$$"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)
cleanup_remote() {
  ssh "${SSH_OPTS[@]}" "$HOST" "rm -f '$REMOTE_TMP_APK' '$REMOTE_TMP_TOOL' /tmp/music-apk-seed-$$.apk 2>/dev/null || true" || true
}
trap cleanup_remote EXIT

echo "上传 APK 与发布工具到 $HOST ..."
scp "${SSH_OPTS[@]}" -q "$APK" "$HOST:$REMOTE_TMP_APK"
scp "${SSH_OPTS[@]}" -q "$TOOL_LOCAL" "$HOST:$REMOTE_TMP_TOOL"
ssh "${SSH_OPTS[@]}" "$HOST" "sudo -n install -d -m 755 /opt/music-server && sudo -n install -m 755 '$REMOTE_TMP_TOOL' /opt/music-server/apkrelease && sudo -n install -d -m 755 '$RELEASE_DIR/files'"

if [[ -n "$SEED" ]]; then
  if [[ ! -f "$SEED" ]]; then echo "错误：--seed 文件不存在：$SEED" >&2; exit 1; fi
  SEED_BADGING="$("$AAPT2" dump badging "$SEED" 2>/dev/null | awk 'NR==1{print}')"
  SEED_CODE="$(echo "$SEED_BADGING" | sed -nE "s/.*versionCode='([^']+)'.*/\1/p")"
  if [[ ! "$SEED_CODE" =~ ^[0-9]+$ ]]; then echo "错误：无法解析 --seed APK 的 versionCode" >&2; exit 1; fi
  REMOTE_TMP_SEED="/tmp/music-apk-seed-$$.apk"
  scp "${SSH_OPTS[@]}" -q "$SEED" "$HOST:$REMOTE_TMP_SEED"
  ssh "${SSH_OPTS[@]}" "$HOST" "sudo -n install -m 644 '$REMOTE_TMP_SEED' '$RELEASE_DIR/files/app-$SEED_CODE.apk' && rm -f '$REMOTE_TMP_SEED'"
  echo "已注入历史版本基线：v$SEED_CODE"
fi

ARGS=(
  -dir "$RELEASE_DIR"
  -apk "$REMOTE_TMP_APK"
  -package-name "$PACKAGE_NAME"
  -version-code "$VERSION_CODE"
  -version-name "$VERSION_NAME"
  -signer-sha256 "$SIGNER_SHA"
  -min-supported-version-code "$MIN_SUPPORTED"
  -keep "$KEEP"
  -notes "$NOTES"
)
if [[ "$MANDATORY" == "1" ]]; then ARGS+=(-mandatory); fi

echo "生成差分包并原子更新发布清单 ..."
# 远端参数经 printf %q 安全转义
REMOTE_CMD="sudo -n /opt/music-server/apkrelease"
for arg in "${ARGS[@]}"; do
  REMOTE_CMD+=" $(printf '%q' "$arg")"
done
ssh "${SSH_OPTS[@]}" "$HOST" "$REMOTE_CMD && sudo -n chown -R music:music '$RELEASE_DIR' && sudo -n chmod -R u+rwX,go+rX '$RELEASE_DIR'"

echo "验证线上发布接口 ..."
LATEST_JSON="$(curl -fsS "$PUBLIC_BASE/api/v1/app/release/latest")"
echo "$LATEST_JSON" | python3 -m json.tool
echo "$LATEST_JSON" | python3 -c '
import json, sys
m = json.load(sys.stdin)
assert m.get("version_code") is not None, "missing version_code"
notes = (m.get("notes") or "").strip()
assert notes, "missing release notes"
print("release note:", notes.splitlines()[0])
for p in m.get("patches", []):
    print("patch", p["from_version_code"], "->", p["to_version_code"], p["size"], "bytes")
'
echo "发布完成：$PACKAGE_NAME $VERSION_NAME ($VERSION_CODE)"
