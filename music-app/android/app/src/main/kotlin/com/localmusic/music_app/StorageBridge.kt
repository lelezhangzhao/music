package com.localmusic.music_app

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File

/** 提供内部存储/Music/yue 缓存目录信息与「所有文件访问」授权入口。 */
object StorageBridge {
    const val CHANNEL = "com.localmusic.music_app/storage"
    private const val DIRECTORY_NAME = "yue"

    private var appContext: Context? = null
    private var channel: MethodChannel? = null

    fun attach(context: Context, messenger: BinaryMessenger) {
        appContext = context.applicationContext
        val methodChannel = MethodChannel(messenger, CHANNEL)
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getCacheDirInfo" -> result.success(cacheDirInfo())
                "requestAccess" -> result.success(requestAccess())
                "scanFiles" -> {
                    val paths = call.argument<List<*>>("paths")
                        ?.mapNotNull { it as? String }
                        ?: emptyList()
                    scanFiles(paths)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
        channel = methodChannel
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun publicDir(): File = File(
        Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC),
        DIRECTORY_NAME,
    )

    private fun cacheDirInfo(): Map<String, Any> {
        val ctx = appContext
        return mapOf(
            "public_path" to publicDir().absolutePath,
            "fallback_path" to File(ctx?.filesDir, "audio_cache").absolutePath,
            "granted" to hasAccess(ctx),
            "sdk_int" to Build.VERSION.SDK_INT,
        )
    }

    private fun hasAccess(context: Context?): Boolean {
        if (context == null) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            return Environment.isExternalStorageManager()
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            return context.checkSelfPermission(
                android.Manifest.permission.WRITE_EXTERNAL_STORAGE,
            ) == PackageManager.PERMISSION_GRANTED
        }
        return true
    }

    /** 通知系统媒体库扫描/移除公共目录下的文件，让 Poweramp 等本地播放器及时收录。 */
    private fun scanFiles(paths: List<String>) {
        val ctx = appContext ?: return
        val valid = paths.filter { it.isNotBlank() }.toTypedArray()
        if (valid.isEmpty()) return
        try {
            MediaScannerConnection.scanFile(ctx, valid, null, null)
        } catch (_: Exception) {
        }
    }

    private fun requestAccess(): Boolean {
        val ctx = appContext ?: return false
        return try {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Intent(
                    Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                    Uri.parse("package:${ctx.packageName}"),
                )
            } else {
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:${ctx.packageName}"),
                )
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            ctx.startActivity(intent)
            true
        } catch (e: Exception) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                return try {
                    val fallback = Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                    fallback.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    ctx.startActivity(fallback)
                    true
                } catch (_: Exception) {
                    false
                }
            }
            false
        }
    }
}
