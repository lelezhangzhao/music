package com.localmusic.music_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import com.ryanheise.audioservice.AudioServicePlugin
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/**
 * 桌面小部件冷启动播放宿主服务。
 *
 * 小部件点击时若 audio_service 共享引擎尚未运行，WidgetBridge 冷路径会启动本服务：
 * 拉起与 audio_service 完全一致的共享 FlutterEngine（同一 cache id 与默认入口），
 * 挂载不依赖 Activity 的原生桥并把按钮指令交给 Dart 后台起播，全程不打开 App 界面。
 *
 * 自身以 mediaPlayback 前台服务运行：小部件点击属于 Android 12+ 后台启动 FGS 的
 * 用户交互豁免；保持前台还能让 audio_service 起播时的 startForegroundService 不被
 * 系统拒绝，避免进程被杀导致播放中断。
 */
class WidgetPlaybackHostService : Service() {
    private val handler = Handler(Looper.getMainLooper())
    private var attachedEngine: FlutterEngine? = null
    private var startedAtMs = 0L
    private var sawNotPlaying = false
    private var playingSeen = false
    private var lastPlayingAtMs = 0L

    private val pollRunnable = Runnable { pollPlaybackState() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Android 8+ startForegroundService 要求 5s 内进入前台：先前台，再拉引擎。
        // 这里必须最先执行，确保小部件直接拉起服务时进程立刻提升为 FGS，不被系统/MIUI 冻结。
        enterForeground()
        if (startedAtMs == 0L) startedAtMs = SystemClock.elapsedRealtime()
        val control = intent?.getStringExtra(WidgetBridge.EXTRA_CONTROL)
        if (!control.isNullOrEmpty()) {
            handOffControl(control)
        }
        schedulePoll(0L)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        attachedEngine = null
        try {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
        // 共享 FlutterEngine 由 audio_service / FlutterEngineCache 管理，此处不 destroy。
        super.onDestroy()
    }

    /**
     * 把按钮指令交给 Flutter：
     * - 已有活跃通道（App 界面或共享引擎正在运行）→ 直接转发（服务本身已前台，进程不会被冻结）；
     * - 首次接入引擎 → attach(initialControl)，由 Dart 启动后 consumePendingControl 消费；
     * - 同一引擎尚未就绪 → 更新 pendingControl，避免指令丢失。
     */
    private fun handOffControl(control: String) {
        val ctx = applicationContext
        if (WidgetBridge.hasChannel()) {
            WidgetBridge.dispatchControl(ctx, control)
            return
        }
        val engine = obtainSharedEngine() ?: run {
            Log.w(TAG, "shared engine unavailable, control=$control")
            return
        }
        if (engine !== attachedEngine) {
            attachedEngine = engine
            try {
                WidgetBridge.trackEngine(engine)
                val messenger = engine.dartExecutor.binaryMessenger
                WidgetBridge.attach(ctx, messenger, control)
                StorageBridge.attach(ctx, messenger)
                StreamServiceBridge.attach(ctx, messenger)
                AudioRouteBridge.attach(ctx, messenger)
                UpdateBridge.attach(ctx, messenger)
                // NotificationPermissionBridge 需要 Activity，headless 场景跳过；
                // 其 Dart 调用均有 try/catch 兜底。
                Log.i(TAG, "attached audio_service engine, control=$control")
            } catch (e: Exception) {
                Log.w(TAG, "attach bridges on widget host failed", e)
                attachedEngine = null
            }
            return
        }
        // 引擎已存在但 Dart 侧尚未就绪：同 messenger 只更新 pendingControl。
        try {
            WidgetBridge.attach(ctx, engine.dartExecutor.binaryMessenger, control)
        } catch (e: Exception) {
            Log.w(TAG, "queue pending widget control failed", e)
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

    private fun schedulePoll(delayMs: Long) {
        handler.removeCallbacks(pollRunnable)
        handler.postDelayed(pollRunnable, delayMs)
    }

    /**
     * 轮询 music_widget_state（WidgetSync 的 updateState 写入）：
     * - 启动后约 90s 仍未开始播放则 stopSelf（如无播放快照、指令无曲目可播）；
     * - 播放开始后保持前台；停止播放约 60s 无播放再 stopSelf。
     * 初始 playing=true 可能是上次进程被杀残留：须先观察到一次 playing=false 才计入，
     * 避免残留值让服务永不退出（WidgetSync 构造时会立刻推送一份 playing=false 重置）。
     */
    private fun pollPlaybackState() {
        val playing = try {
            getSharedPreferences(PREFS_NAME, MODE_PRIVATE).getBoolean("playing", false)
        } catch (_: Exception) {
            false
        }
        val now = SystemClock.elapsedRealtime()
        if (!playing) sawNotPlaying = true
        if (playing && sawNotPlaying) {
            playingSeen = true
            lastPlayingAtMs = now
        }
        if (playingSeen) {
            if (!playing && now - lastPlayingAtMs >= IDLE_STOP_MS) {
                stopSelf()
                return
            }
        } else if (now - startedAtMs >= START_TIMEOUT_MS) {
            stopSelf()
            return
        }
        handler.postDelayed(pollRunnable, POLL_INTERVAL_MS)
    }

    private fun buildNotification(): Notification {
        val ctx = applicationContext
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    getString(R.string.widget_playback_host_channel_name),
                    NotificationManager.IMPORTANCE_MIN,
                )
                channel.description = getString(R.string.widget_playback_host_channel_desc)
                channel.setShowBadge(false)
                channel.setSound(null, null)
                manager.createNotificationChannel(channel)
            }
        }
        val openIntent = Intent(ctx, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        val pending = PendingIntent.getActivity(ctx, 201, openIntent, pendingFlags)
        return NotificationCompat.Builder(ctx, CHANNEL_ID)
            .setContentTitle(getString(R.string.widget_default_title))
            .setContentText(getString(R.string.widget_playback_host_text))
            .setSmallIcon(R.drawable.ic_stat_music)
            .setContentIntent(pending)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .build()
    }

    companion object {
        private val TAG = WidgetBridge.TAG
        private const val PREFS_NAME = "music_widget_state"
        private const val CHANNEL_ID = "widget_playback_host_v1"
        private const val NOTIFICATION_ID = 47202
        private const val ENGINE_CACHE_ID = "audio_service_engine"
        private const val POLL_INTERVAL_MS = 1000L
        private const val START_TIMEOUT_MS = 90_000L
        private const val IDLE_STOP_MS = 60_000L

        /** 构造给 PendingIntent.getForegroundService / startForegroundService 使用的控制 Intent。 */
        fun controlIntent(context: Context, control: String): Intent {
            return Intent(context, WidgetPlaybackHostService::class.java).apply {
                if (control.isNotEmpty()) putExtra(WidgetBridge.EXTRA_CONTROL, control)
            }
        }

        /**
         * 冷路径入口：后台启动宿主服务并带上按钮指令。
         * 返回 false 时调用方（WidgetBridge.dispatchControl）会自行回退 launchApp。
         */
        fun start(context: Context, control: String): Boolean {
            val ctx = context.applicationContext
            return try {
                val intent = controlIntent(ctx, control)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    ctx.startForegroundService(intent)
                } else {
                    ctx.startService(intent)
                }
                true
            } catch (e: Exception) {
                Log.w(TAG, "start widget playback host failed", e)
                false
            }
        }
    }
}
