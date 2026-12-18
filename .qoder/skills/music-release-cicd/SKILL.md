---
name: music-release-cicd
description: 本地曲库音乐项目的发布流程规范：每次代码改动必须 commit 并 push 到 GitHub 远端（lelezhangzhao/music），等远端 GitHub Actions CI 全部通过后，才能构建 APK 并部署到手机。适用于任何修改 music-app / music-server / music-agent / deploy 之后，或用户要求构建 APK、安装/部署到手机、发布更新时。
---

# 音乐项目发布流程（push → 远端 CI 绿灯 → 部署手机）

仓库：`git@github.com:lelezhangzhao/music.git`（公开仓库；工作目录 `/home/zhangzhao/音乐`，主分支 `main`，本机 SSH key 已授权，`git push` 免密）。

**硬性规则：任何改动都要先提交并 push；等远端 GitHub Actions 对本次提交的 CI 全绿（所有 job conclusion=success）后才能部署到手机。CI 未完成或失败时禁止部署，先修复并重新 push，直到绿灯。**

## 1. 提交并推送

```bash
cd /home/zhangzhao/音乐
git status && git add -A && git commit -m "<type>: <说明>"
git push origin main
```

- 公开仓库：严禁提交真实密钥/凭证（`.quark_cookie`、`music-agent/config.yaml`、`deploy/prod/secrets.env`、`deploy/prod/music-server.yaml`、`deploy/prod/turnserver.conf`、测试脚本里的真实密码等），它们已在根 `.gitignore` 排除；新配置请使用 `*.example.yaml` 模板。
- 大文件不进库：`downloads/`、`logs/`、`.tools/`、`build/`、`bin/`、`data/`、`*.tar.gz` 已在根 `.gitignore` 排除。

## 2. 等待远端 CI 通过（`.github/workflows/ci.yml`）

CI 作业：`Flutter analyze + test + build APK`（music-app）与 `Go build + vet + test`（music-server、music-agent）。

用当前 HEAD 的 commit 轮询（GitHub 匿名 API 限 60 次/小时，间隔 20-30 秒）：

```bash
cd /home/zhangzhao/音乐
SHA=$(git rev-parse HEAD)
curl -s "https://api.github.com/repos/lelezhangzhao/music/actions/runs?head_sha=$SHA&per_page=5" \
  | python3 -c "import json,sys; [print(r['id'], r['event'], r['status'], r.get('conclusion')) for r in json.load(sys.stdin)['workflow_runs']]"
```

- 等到本次提交的 run 为 `completed` 且 `conclusion` 为 `success` 才继续。
- 若 `failure`/`cancelled`：查失败 job/step（`curl -s https://api.github.com/repos/lelezhangzhao/music/actions/runs/<run_id>/jobs`），本地复现修复（`flutter analyze --no-fatal-infos --no-fatal-warnings`、`flutter test`、`go build/vet/test`），重新 commit+push 再等绿灯。
- CI 的 Analyze 使用 `flutter analyze --no-fatal-infos --no-fatal-warnings`（仅 error 级失败，既有 info/warning 已放行）。
- 部署前确认绿灯对应的是最新 HEAD 的 commit。

## 3. 部署到手机（仅 CI 成功后执行）

环境：Flutter `/home/zhangzhao/flutter-sdk`、JDK21 `/home/zhangzhao/music-tools/jdk21`、Android SDK `/home/zhangzhao/music-tools/android-sdk`；手机 Redmi Note 12 Turbo（adb 序列号 `9435294a`）插在 Windows 主机 `zhaozhang@10.24.96.57` 上；包名 `com.localmusic.music_app`。

**Release Note 要求：每次发版前为当前 `versionCode` 在 `music-app/assets/release_notes.json` 写明 Release Note；发布线上热更新 `deploy/scripts/publish-apk.sh <apk>` 时会自动读取该条目（也可用 `--notes` 覆盖），缺少说明会直接失败。**

1) 构建 release APK（增量约 5-15 秒）：

```bash
cd /home/zhangzhao/音乐/music-app
export JAVA_HOME=/home/zhangzhao/music-tools/jdk21 ANDROID_SDK_ROOT=/home/zhangzhao/music-tools/android-sdk
/home/zhangzhao/flutter-sdk/bin/flutter --no-version-check build apk --release --target-platform android-arm64
```

2) 传到 Windows 主机：

```bash
scp -o BatchMode=yes -i ~/.ssh/id_rsa build/app/outputs/flutter-apk/app-release.apk "zhaozhang@10.24.96.57:C:/Users/zhaozhang/music-app-release.apk"
```

3) 在 Windows 主机用 PowerShell 执行 adb 安装（adb 路径 `D:\Program Files (x86)\Tencent\微信web开发者工具\bin\adb-win\adb.exe`；脚本用 UTF-16LE + base64 经 `-EncodedCommand` 传递，输出经 `iconv -f GBK -t UTF-8 -c` 转码）：

```bash
python3 - <<'EOF' > /tmp/ps_install.txt
import base64
script = r'''
$ProgressPreference = 'SilentlyContinue'
$adb = 'D:\Program Files (x86)\Tencent\微信web开发者工具\bin\adb-win\adb.exe'
& $adb devices
& $adb install -r C:\Users\zhaozhang\music-app-release.apk
'''
print(base64.b64encode(script.encode('utf-16-le')).decode())
EOF
ssh -o BatchMode=yes -i ~/.ssh/id_rsa zhaozhang@10.24.96.57 "powershell -NoProfile -EncodedCommand $(cat /tmp/ps_install.txt)" 2>&1 | iconv -f GBK -t UTF-8 -c
```

输出 `Success` 即部署完成。

## 注意事项

- 手机可能锁屏或被用户使用中，避免执行 `am force-stop`、`am start` 等打断用户的命令；排查优先用只读命令（`logcat -d`、`dumpsys`、`screencap`）。
- MIUI 可能限制 `adb shell input tap`（SecurityException），不要依赖模拟点击完成交互。
- 部署完成后向用户汇报：commit、CI run 状态与部署结果。
