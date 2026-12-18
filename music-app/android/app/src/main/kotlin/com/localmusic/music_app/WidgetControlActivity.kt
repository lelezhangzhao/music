package com.localmusic.music_app

import android.app.Activity
import android.os.Bundle
import android.util.Log

/**
 * 桌面小部件按钮的透明 trampoline Activity。
 *
 * Android 12+（Android 15 尤其严格）会拒绝后台直接启动前台服务：小部件
 * PendingIntent 直接走 getForegroundService 时，AMS 以
 * "Background start not allowed" 拦截，服务根本不会创建。
 * 改为 PendingIntent.getActivity 拉起本透明 Activity，在 onResume（进程处于
 * 前台、用户刚点击小部件）时再启动 WidgetPlaybackHostService，随后立即 finish，
 * 全程不显示界面、不进入最近任务。
 */
class WidgetControlActivity : Activity() {
    private var handled = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        overridePendingTransition(0, 0)
    }

    override fun onResume() {
        super.onResume()
        if (!handled) {
            handled = true
            val control = intent?.getStringExtra(WidgetBridge.EXTRA_CONTROL)
            if (!control.isNullOrEmpty()) {
                Log.i(WidgetBridge.TAG, "widget control activity: $control")
                try {
                    WidgetBridge.dispatchControl(applicationContext, control)
                } catch (e: Exception) {
                    Log.w(WidgetBridge.TAG, "dispatch widget control failed", e)
                }
            }
        }
        finish()
        overridePendingTransition(0, 0)
    }
}
