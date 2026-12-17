package com.localmusic.music_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder

/**
 * 前台保活服务：让 App 切到后台时不被系统/MIUI 冻结，
 * 保证 Poweramp 等外部播放器仍能访问 127.0.0.1 上的本机流代理（P2P 隧道 + 本地缓存）。
 */
class StreamKeepAliveService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        try {
            startForeground(NOTIFICATION_ID, buildNotification())
        } catch (_: Exception) {
            // 无法进入前台时不主动停止，交给系统按 START_STICKY 稍后重建。
        }
        // 被系统回收后自动重建，保证 Poweramp 播放期间流代理持续在线。
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // 划掉最近任务卡片后仍保持前台保活，若通知被清理则重新置为前台。
        try {
            startForeground(NOTIFICATION_ID, buildNotification())
        } catch (_: Exception) {
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        try {
            @Suppress("DEPRECATION")
            stopForeground(true)
        } catch (_: Exception) {
        }
        super.onDestroy()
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
        private const val CHANNEL_ID = "stream_keep_alive_v2"
        private const val LEGACY_CHANNEL_ID = "stream_keep_alive"
        private const val NOTIFICATION_ID = 47201

        fun start(context: Context) {
            val ctx = context.applicationContext
            try {
                val intent = Intent(ctx, StreamKeepAliveService::class.java)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    ctx.startForegroundService(intent)
                } else {
                    ctx.startService(intent)
                }
            } catch (_: Exception) {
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
