package com.localmusic.music_app

import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest

/**
 * 应用热更新原生桥：
 * - 读取当前安装包版本/签名/路径与应用私有 updates 目录；
 * - 计算文件 SHA-256，解析待安装 APK 的包名/版本/签名；
 * - 检查「安装未知应用」权限、打开授权页、通过 FileProvider 拉起系统安装器。
 */
object UpdateBridge {
    const val CHANNEL = "com.localmusic.music_app/update"

    private var appContext: Context? = null
    private var channel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    fun attach(context: Context, messenger: BinaryMessenger) {
        appContext = context.applicationContext
        val methodChannel = MethodChannel(messenger, CHANNEL)
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppInfo" -> result.success(appInfo())
                "sha256File" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.error("bad_args", "path is required", null)
                    } else {
                        runAsync({ sha256File(File(path)) }, result)
                    }
                }
                "inspectApk" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrEmpty()) {
                        result.error("bad_args", "path is required", null)
                    } else {
                        runAsync({ inspectApk(path) }, result)
                    }
                }
                "canRequestInstall" -> result.success(canRequestInstall())
                "openInstallPermissionSettings" -> result.success(openInstallPermissionSettings())
                "installApk" -> {
                    val path = call.argument<String>("path") ?: ""
                    result.success(installApk(path))
                }
                "getFreeBytes" -> result.success(freeBytes(call.argument<String>("path")))
                else -> result.notImplemented()
            }
        }
        channel = methodChannel
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
    }

    private fun runAsync(task: () -> Any?, result: MethodChannel.Result) {
        Thread {
            try {
                val value = task()
                mainHandler.post { result.success(value) }
            } catch (e: Exception) {
                mainHandler.post {
                    result.error("update_error", e.message ?: e.javaClass.simpleName, null)
                }
            }
        }.start()
    }

    private fun signingFlags(): Int {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            return PackageManager.GET_SIGNING_CERTIFICATES
        }
        @Suppress("DEPRECATION")
        val legacy = PackageManager.GET_SIGNATURES
        return legacy
    }

    private fun packageVersionCode(info: PackageInfo): Long {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            return info.longVersionCode
        }
        @Suppress("DEPRECATION")
        val legacy = info.versionCode
        return legacy.toLong()
    }

    private fun certificateSha256(info: PackageInfo?): String? {
        if (info == null) return null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signingInfo = info.signingInfo ?: return null
            val signers = signingInfo.apkContentsSigners
            val signature = signers?.lastOrNull() ?: signingInfo.signingCertificateHistory?.lastOrNull()
            val bytes = signature?.toByteArray() ?: return null
            return if (bytes.isEmpty()) null else sha256Hex(bytes)
        }
        @Suppress("DEPRECATION")
        val signatures = info.signatures
        val bytes = signatures?.firstOrNull()?.toByteArray() ?: return null
        return if (bytes.isEmpty()) null else sha256Hex(bytes)
    }

    private fun appInfo(): Map<String, Any?> {
        val ctx = appContext ?: return emptyMap<String, Any?>()
        val pm = ctx.packageManager
        val flags = signingFlags()
        val pkgInfo: PackageInfo? = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageInfo(
                    ctx.packageName,
                    PackageManager.PackageInfoFlags.of(flags.toLong()),
                )
            } else {
                @Suppress("DEPRECATION")
                val legacy = pm.getPackageInfo(ctx.packageName, flags)
                legacy
            }
        } catch (_: Exception) {
            null
        }
        val appInfo = pkgInfo?.applicationInfo
        val updatesDir = File(ctx.filesDir, "updates")
        return mapOf(
            "package_name" to ctx.packageName,
            "version_code" to (pkgInfo?.let { packageVersionCode(it) } ?: 0L),
            "version_name" to (pkgInfo?.versionName ?: ""),
            "source_dir" to (appInfo?.sourceDir ?: ""),
            "updates_dir" to updatesDir.absolutePath,
            "signer_sha256" to (certificateSha256(pkgInfo) ?: ""),
            "sdk_int" to Build.VERSION.SDK_INT,
        )
    }

    private fun inspectApk(path: String): Map<String, Any?>? {
        val ctx = appContext ?: return null
        if (!File(path).exists()) return null
        val pm = ctx.packageManager
        val flags = signingFlags()
        val info = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageArchiveInfo(
                    path,
                    PackageManager.PackageInfoFlags.of(flags.toLong()),
                )
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageArchiveInfo(path, flags)
            }
        } catch (_: Exception) {
            null
        } ?: return null
        return mapOf(
            "package_name" to (info.packageName ?: ""),
            "version_code" to packageVersionCode(info),
            "version_name" to (info.versionName ?: ""),
            "signer_sha256" to (certificateSha256(info) ?: ""),
        )
    }

    private fun sha256File(file: File): String {
        if (!file.exists()) throw IllegalArgumentException("文件不存在：${file.name}")
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read <= 0) break
                digest.update(buffer, 0, read)
            }
        }
        return hex(digest.digest())
    }

    private fun sha256Hex(data: ByteArray): String =
        hex(MessageDigest.getInstance("SHA-256").digest(data))

    private fun hex(bytes: ByteArray): String {
        val out = StringBuilder(bytes.size * 2)
        for (b in bytes) {
            val v = b.toInt() and 0xff
            out.append("0123456789abcdef"[v ushr 4])
            out.append("0123456789abcdef"[v and 0x0f])
        }
        return out.toString()
    }

    private fun canRequestInstall(): Boolean {
        val ctx = appContext ?: return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            return ctx.packageManager.canRequestPackageInstalls()
        }
        return true
    }

    private fun openInstallPermissionSettings(): Boolean {
        val ctx = appContext ?: return false
        return try {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${ctx.packageName}"),
                )
            } else {
                Intent(Settings.ACTION_SECURITY_SETTINGS)
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            ctx.startActivity(intent)
            true
        } catch (_: Exception) {
            try {
                val fallback = Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:${ctx.packageName}"),
                )
                fallback.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                ctx.startActivity(fallback)
                true
            } catch (_: Exception) {
                false
            }
        }
    }

    private fun installApk(path: String): Map<String, Any?> {
        val ctx = appContext ?: return mapOf("ok" to false, "status" to "not_supported")
        val file = File(path)
        if (!file.exists()) return mapOf("ok" to false, "status" to "file_not_found")
        if (!canRequestInstall()) {
            return mapOf("ok" to false, "status" to "permission_required")
        }
        return try {
            val uri = FileProvider.getUriForFile(ctx, "${ctx.packageName}.fileprovider", file)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                clipData = ClipData.newRawUri("apk", uri)
            }
            ctx.startActivity(intent)
            mapOf("ok" to true, "status" to "started")
        } catch (e: Exception) {
            mapOf(
                "ok" to false,
                "status" to "error",
                "message" to (e.message ?: e.javaClass.simpleName),
            )
        }
    }

    private fun freeBytes(path: String?): Long {
        val ctx = appContext ?: return 0L
        var dir = if (!path.isNullOrEmpty()) File(path) else File(ctx.filesDir, "updates")
        while (!dir.exists() && dir.parentFile != null) {
            dir = dir.parentFile ?: break
        }
        return try {
            StatFs(dir.absolutePath).availableBytes
        } catch (_: Exception) {
            0L
        }
    }
}
