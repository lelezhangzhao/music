package com.localmusic.music_app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** Android 13+ 通知权限桥：通知栏媒体卡片需要 POST_NOTIFICATIONS 授权。 */
object NotificationPermissionBridge {
    private const val CHANNEL = "com.localmusic.music_app/notifications"
    private const val REQUEST_CODE = 9001

    private var appContext: Context? = null
    private var activity: Activity? = null
    private var channel: MethodChannel? = null

    fun attach(context: Context, activity: Activity?, messenger: BinaryMessenger) {
        appContext = context.applicationContext
        this.activity = activity
        val methodChannel = MethodChannel(messenger, CHANNEL)
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "isEnabled" -> result.success(isEnabled())
                "ensurePermission" -> {
                    if (isEnabled()) {
                        result.success(true)
                    } else {
                        request()
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }
        channel = methodChannel
    }

    /** Activity 销毁但共享引擎仍存活时清理 Activity 引用，防止内存泄漏。 */
    fun clearActivity() {
        activity = null
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
        activity = null
    }

    private fun isEnabled(): Boolean {
        val ctx = appContext ?: return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
        }
        return true
    }

    private fun request() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val act = activity ?: return
        try {
            act.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_CODE)
        } catch (_: Exception) {
        }
    }
}
