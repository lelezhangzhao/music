package com.localmusic.music_app

import android.Manifest
import android.app.Activity
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** 通知权限桥：检测通知是否允许、请求 Android 13+ 通知权限、跳转系统通知设置页。 */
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
                "openSettings" -> result.success(openSettings())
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
        val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        if (nm != null && !nm.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            return ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
        }
        return true
    }

    /** 打开系统里本应用的通知设置页（Android 8+）或应用详情页，让用户手动允许通知。 */
    private fun openSettings(): Boolean {
        val ctx = appContext ?: return false
        val act = activity ?: return false
        val packageUri = Uri.parse("package:${ctx.packageName}")
        val primary = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, ctx.packageName)
            }
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = packageUri
            }
        }
        return try {
            act.startActivity(primary.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            true
        } catch (_: Exception) {
            try {
                val fallback = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = packageUri
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                act.startActivity(fallback)
                true
            } catch (_: Exception) {
                false
            }
        }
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
