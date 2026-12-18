package com.localmusic.music_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.ServiceCompat
import com.ryanheise.audioservice.AudioService
import com.ryanheise.audioservice.AudioServicePlugin
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/**
 * 前台保活服务：真正托管共享 FlutterEngine 与 Dart 流代理，让 App 切到后台/划掉界面后
 * 127.0.0.1 上的流代理（P2P 隧道 + 本地缓存）持续在线，Poweramp 等外部播放器不断流。
 *
 * 旧实现只调用 startForeground 而不持有引擎：audio_service 在 Activity 脱离且 AudioService
 * 仅是 bind 状态时会 disconnect → AudioService.onDestroy → disposeFlutterEngine() 销毁共享
 * 引擎，Dart 代理随之消失；被系统杀死后 START_STICKY 重建的也只是空壳。
 * 现在服务启动时复用 audio_service 的共享引擎（同一 cache id 与入口）并挂载全部原生桥，
 * 同时自己 bindService(AudioService) 保持其存活，避免 Activity 解绑时被销毁。
 */
class StreamKeepAliveService : Service() {
    private var attachedEngine: FlutterEngine? = null
    private var audioServiceBound = false

    private val audioServiceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {}

        override fun onServiceDisconnected(name: ComponentName?) {
            audioServiceBound = false
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Android 8+ startForegroundService 要求 5s 内进入前台：先前台再拉引擎。
        enterForeground()
        ensureEngineHosted()
        // 被系统回收后自动重建，重建时再次拉起共享引擎与流代理。
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // 划掉最近任务卡片后仍保持前台保活，并确认引擎与 AudioService 绑定仍在。
        enterForeground()
        ensureEngineHosted()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        attachedEngine = null
        if (audioServiceBound) {
            audioServiceBound = false
            try {
                applicationContext.unbindService(audioServiceConnection)
            } catch (_: Exception) {
            }
        }
        try {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
        super.onDestroy()
    }

    private fun enterForeground() {
        try {
            val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
            } else {
                0
            }
            ServiceCompat.startForeground(this, NOTIFICATION_ID, buildNotification(), type)
        } catch (e: Exception) {
            Log.w(TAG, "startForeground failed", e)
        }
    }

    /**
     * 获取/创建 audio_service 共享引擎并挂载不依赖 Activity 的原生桥。
     * 引擎创建会执行 Dart main → AppController.init → 登录恢复 → 启动流代理与播放列表刷新。
     */
    private fun ensureEngineHosted() {
        val ctx = applicationContext
        val engine = obtainSharedEngine() ?: return
        if (engine !== attachedEngine) {
            attachedEngine = engine
            try {
                WidgetBridge.trackEngine(engine)
                val messenger = engine.dartExecutor.binaryMessenger
                WidgetBridge.attach(ctx, messenger, null)
                StorageBridge.attach(ctx, messenger)
                StreamServiceBridge.attach(ctx, messenger)
                AudioRouteBridge.attach(ctx, messenger)
                UpdateBridge.attach(ctx, messenger)
                Log.i(TAG, "shared engine attached for keepalive")
            } catch (e: Exception) {
                Log.w(TAG, "attach bridges on keepalive failed", e)
                attachedEngine = null
            }
        }
        bindAudioService()
    }

    /**
     * 额外持有 AudioService 的绑定：audio_service 插件在 Activity 脱离时会解绑自己的
     * MediaBrowser 连接，若 AudioService 未被绑定/启动就会被销毁并连带销毁共享引擎。
     * 只要本服务保活期间绑定还在，音频服务与 FlutterEngine 就保持存活。
     */
    private fun bindAudioService() {
        if (audioServiceBound) return
        try {
            val intent = Intent(applicationContext, AudioService::class.java)
            audioServiceBound = applicationContext.bindService(
                intent,
                audioServiceConnection,
                Context.BIND_AUTO_CREATE,
            )
            if (!audioServiceBound) {
                Log.w(TAG, "bind AudioService returned false")
            }
        } catch (e: Exception) {
            audioServiceBound = false
            Log.w(TAG, "bind AudioService failed", e)
        }
    }

    /** 获取/创建 audio_service 共享引擎：复用插件公开方法，保证 cache id/入口完全一致。 */
    private fun obtainSharedEngine(): FlutterEngine? {
        return try {
            AudioServicePlugin.getFlutterEngine(applicationContext)
        } catch (e: Exception) {
            Log.w(TAG, "AudioServicePlugin.getFlutterEngine failed, fallback", e)
            try {
                val cache = FlutterEngineCache.getInstance()
                cache.get(ENGINE_CACHE_ID) ?: FlutterEngine(applicationContext).also { engine ->
                    engine.dartExecutor.executeDartEntrypoint(
                        DartExecutor.DartEntrypoint.createDefault(),
                    )
                    cache.put(ENGINE_CACHE_ID, engine)
                }
            } catch (e2: Exception) {
                Log.w(TAG, "create shared engine failed", e2)
                null
            }
        }
    }

    private fun buildNotification(): Notification {
        val ctx = applicationContext
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "本地曲库后台保活",
                    NotificationManager.IMPORTANCE_MIN,
                )
                channel.description = "静默保持本机流代理运行，供 Poweramp 等外部播放器访问"
                channel.setShowBadge(false)
                channel.setSound(null, null)
                manager.createNotificationChannel(channel)
            }
            // 清理旧渠道，确保已安装设备也应用最低重要级别。
            manager.deleteNotificationChannel(LEGACY_CHANNEL_ID)
        }
        val openIntent = Intent(ctx, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        val pending = PendingIntent.getActivity(ctx, 0, openIntent, pendingFlags)
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(ctx, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(ctx).setPriority(Notification.PRIORITY_MIN)
        }
        return builder
            .setContentTitle("本地曲库后台保活")
            .setContentText("正在保持本机流代理运行，播放不中断")
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentIntent(pending)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()
    }

    companion object {
        private const val TAG = "MusicKeepAlive"
        private const val CHANNEL_ID = "stream_keep_alive_v2"
        private const val LEGACY_CHANNEL_ID = "stream_keep_alive"
        private const val NOTIFICATION_ID = 47201
        private const val ENGINE_CACHE_ID = "audio_service_engine"

        fun start(context: Context) {
            val ctx = context.applicationContext
            try {
                val intent = Intent(ctx, StreamKeepAliveService::class.java)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    ctx.startForegroundService(intent)
                } else {
                    ctx.startService(intent)
                }
            } catch (e: Exception) {
                Log.w(TAG, "start keepalive failed", e)
            }
        }

        fun stop(context: Context) {
            val ctx = context.applicationContext
            try {
                ctx.stopService(Intent(ctx, StreamKeepAliveService::class.java))
            } catch (_: Exception) {
            }
        }
    }
}
