---
name: music-release-cicd
description: 本音乐项目修改 music-app 的任何用户可见内容（包括删除文案、样式和逻辑）前必须使用。默认执行分支开发、验证、CI、打包、发布、Windows 真机覆盖安装及版本核验。用户要求发布或安装 APK 时也使用。
---

先读取项目根目录 .qoder/skills/music-release-cicd/SKILL.md，遵守其中的分支、授权、CI 和安装流程。客户端改动默认要求交付到手机，不以测试通过或构建成功代替安装；仅咨询、仅测试或用户明确不发布时除外。

1. 开始时把发布、安装、核验列为完成条件。核对当前分支、线上版本、手机版本及未提交变更；用独立工作区隔离无关修改，不全量暂存。缺少 Git 公开提交和合并授权时先确认，不绕过 CI。
2. 更新版本号与对应发布说明，运行本地检查。按原规范检查功能分支和 main 对应 SHA 的 Actions；通过后从已验证版本构建签名 APK，校验包名、版本、签名和 SHA-256，使用 deploy/scripts/publish-apk.sh 发布并核对线上版本。
3. 手机接在原规范指定的 Windows 主机上，不以 Linux 的 USB 状态判断。通过 SSH 在 Windows 上用 adb -P 5041 devices -l 核对指定序列号，核对传输后文件摘要，再用 adb -P 5041 -s 9435294a install -r 覆盖安装。不得卸载、清数据或强停。
4. 必须同时检查 Success 和 adb -P 5041 -s 9435294a shell dumpsys package com.localmusic.music_app 中的 versionName、versionCode。汇报提交、CI、发布和安装实测结果。设备离线、安装失败或门禁阻塞时明确未完成步骤和原因，不声称已安装。
