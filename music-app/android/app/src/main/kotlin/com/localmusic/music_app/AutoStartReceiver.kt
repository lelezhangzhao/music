package com.localmusic.music_app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

/**
 * 应用更新完成或设备开机后，若用户已登录且启用过后台保活/播放列表导出，
 * 自动恢复前台保活服务与流代理，避免覆盖安装后进程被杀导致 Poweramp 播放失败。
 * 系统从后台限制启动前台服务时会被系统拒绝，这里静默兜底，不影响下次打开 App。
 */
class AutoStartReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_MY_PACKAGE_REPLACED &&
            action != Intent.ACTION_BOOT_COMPLETED &&
            action != ACTION_QUICKBOOT_POWERON
        ) {
            return
        }
        if (!shouldAutoStart(context)) return
        Log.i(TAG, "auto start keepalive after $action")
        StreamKeepAliveService.start(context)
    }

    private fun shouldAutoStart(context: Context): Boolean {
        return try {
            // SharedPreferences 插件（legacy）把 Dart 侧 key 存为 flutter.<key>。
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val token = prefs.getString(KEY_TOKEN, null)
            if (token.isNullOrEmpty() && !prefs.getBoolean("flutter.device_login", false)) return false
            if (prefs.contains(KEY_KEEPALIVE)) {
                prefs.getBoolean(KEY_KEEPALIVE, false)
            } else {
                prefs.getBoolean(KEY_PLAYLIST_ENABLED, false)
            }
        } catch (_: Exception) {
            false
        }
    }

    companion object {
        private const val TAG = "MusicKeepAlive"
        private const val PREFS_NAME = "FlutterSharedPreferences"
        private const val KEY_TOKEN = "flutter.token"
        private const val KEY_KEEPALIVE = "flutter.poweramp_keepalive"
        private const val KEY_PLAYLIST_ENABLED = "flutter.poweramp_playlist_enabled"
        private const val ACTION_QUICKBOOT_POWERON = "android.intent.action.QUICKBOOT_POWERON"
    }
}
