#!/usr/bin/env bash
# worker.py: bash build-trial.sh <snapshot-root> <new-apk>
# 把 <snapshot-root>/music-app 复制到独立构建目录，改试包包名与版本号后构建 release APK。
# 只用于本机试包，不改动正式发布包名 com.localmusic.music_app。
set -euo pipefail

SNAP="${1:-}"
OUT="${2:-}"
if [[ -z "$SNAP" || -z "$OUT" ]]; then
  echo "用法: build-trial.sh <snapshot-root> <new-apk>" >&2
  exit 1
fi

FLUTTER_BIN="${FLUTTER_BIN:-}"
if [[ -z "$FLUTTER_BIN" ]]; then
  if [[ -x /home/zhangzhao/flutter-sdk/bin/flutter ]]; then
    FLUTTER_BIN=/home/zhangzhao/flutter-sdk/bin/flutter
  elif command -v flutter >/dev/null 2>&1; then
    FLUTTER_BIN="$(command -v flutter)"
  else
    echo "找不到 flutter，请设置 FLUTTER_BIN" >&2
    exit 1
  fi
fi
export JAVA_HOME="${JAVA_HOME:-/home/zhangzhao/music-tools/jdk21}"
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-/home/zhangzhao/music-tools/android-sdk}"
export ANDROID_HOME="${ANDROID_HOME:-$ANDROID_SDK_ROOT}"

BUILD_DIR="$(mktemp -d /tmp/music-tiangong-build-XXXXXX)"
trap 'rm -rf "$BUILD_DIR"' EXIT
cp -a "$SNAP/music-app/." "$BUILD_DIR/"

BUILD_GRADLE="$BUILD_DIR/android/app/build.gradle.kts"
PUBSPEC="$BUILD_DIR/pubspec.yaml"
[[ -f "$BUILD_GRADLE" && -f "$PUBSPEC" ]] || { echo "快照缺少 android/app/build.gradle.kts 或 pubspec.yaml" >&2; exit 1; }

python3 - "$BUILD_GRADLE" "$PUBSPEC" <<'PY'
import re
import sys
import time

gradle, pub = sys.argv[1], sys.argv[2]
s = open(gradle, encoding='utf-8').read()
old_id = 'applicationId = "com.localmusic.music_app"'
if old_id not in s:
    raise SystemExit('unexpected applicationId in build.gradle.kts')
s = s.replace(old_id, 'applicationId = "com.localmusic.music_app.trial"', 1)
open(gradle, 'w', encoding='utf-8').write(s)

p = open(pub, encoding='utf-8').read()
m = re.search(r'^version:\s*([0-9][0-9.]*)\+[0-9]+\s*$', p, re.M)
if not m:
    raise SystemExit('unexpected version in pubspec.yaml')
base = m.group(1).split('-')[0]
code = 1_000_000_000 + int(time.time()) % 1_000_000_000
p = re.sub(
    r'^version:\s*[0-9][0-9.]*\+[0-9]+\s*$',
    f'version: {base}-trial+{code}',
    p,
    count=1,
    flags=re.M,
)
open(pub, 'w', encoding='utf-8').write(p)
print('trial versionCode:', code)
PY

cd "$BUILD_DIR"
"$FLUTTER_BIN" --no-version-check pub get >/dev/null
"$FLUTTER_BIN" --no-version-check build apk --release --target-platform android-arm64 --no-pub

APK="$BUILD_DIR/build/app/outputs/flutter-apk/app-release.apk"
[[ -f "$APK" ]] || { echo "构建产物缺失: $APK" >&2; exit 1; }

BUILD_TOOLS="$(find "$ANDROID_SDK_ROOT/build-tools" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -1 || true)"
[[ -n "$BUILD_TOOLS" && -x "$BUILD_TOOLS/aapt2" ]] || { echo "找不到 aapt2" >&2; exit 1; }
BADGING="$("$BUILD_TOOLS/aapt2" dump badging "$APK" 2>/dev/null | awk 'NR==1{print}')"
PKG="$(echo "$BADGING" | sed -nE "s/^package: name='([^']+)'.*/\1/p")"
if [[ "$PKG" != "com.localmusic.music_app.trial" ]]; then
  echo "试包包名异常: $PKG" >&2
  exit 1
fi

cp "$APK" "$OUT"
