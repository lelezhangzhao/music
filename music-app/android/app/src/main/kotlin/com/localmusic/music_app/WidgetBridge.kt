package com.localmusic.music_app

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.util.TypedValue
import android.view.View
import android.widget.RemoteViews
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import kotlin.math.max

/** Flutter 与桌面 4×1 小部件之间的桥：状态同步、事件转发与 RemoteViews 渲染。 */
object WidgetBridge {
    const val CHANNEL = "com.localmusic.music_app/widget"
    const val ACTION_CONTROL = "com.localmusic.music_app.WIDGET_CONTROL"
    const val ACTION_WATCHDOG = "com.localmusic.music_app.WIDGET_WATCHDOG"
    const val EXTRA_CONTROL = "widget_control"
    private const val PREFS_NAME = "music_widget_state"
    // 独立租约文件：owner_token（进程级随机 UUID）+ 心跳（elapsedRealtime）
    private const val LEASE_PREFS_NAME = "music_widget_lease"
    private const val LEASE_KEY_TOKEN = "owner_token"
    private const val LEASE_KEY_HEARTBEAT = "heartbeat_at"
    private const val LEASE_TTL_MS = 15_000L
    private const val WATCHDOG_INTERVAL_MS = 25_000L
    private const val WATCHDOG_REQUEST_CODE = 200
    const val TAG = "MusicWidget"
    private const val TICK_FAST_MS = 1000L
    private const val TICK_SLOW_MS = 5000L

    /** 进程级 token：同进程不变，进程重启即变，用于识别 prefs 中旧进程残留。 */
    private val processToken: String = UUID.randomUUID().toString()
    private var appContext: Context? = null
    private var channel: MethodChannel? = null
    private var attachedMessenger: BinaryMessenger? = null

    @Volatile
    private var dartReady = false

    /** 已注册 EngineLifecycleListener 的 engine（按引用去重，destroy 时移除）。 */
    private val trackedEngines = ArrayList<FlutterEngine>()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var tickerDegraded = false

    @Volatile
    private var pendingControl: String? = null

    private data class LyricCue(val timeMs: Long, val text: String)

    private data class WidgetState(
        val hasTrack: Boolean = false,
        val title: String = "本地曲库",
        val artist: String = "选择歌曲开始播放",
        val lyric: String = "",
        val lyricSchedule: List<LyricCue> = emptyList(),
        val ext: String = "",
        val playing: Boolean = false,
        val playMode: String = "sequential",
        val positionMs: Long = 0L,
        val durationMs: Long = 0L,
        val syncedAtMs: Long = 0L,
    )

    private val tickRunnable = object : Runnable {
        override fun run() {
            val ctx = appContext ?: return
            tick(ctx)
        }
    }

    private val coverPalettes = arrayOf(
        intArrayOf(0xFF3B2A6B.toInt(), 0xFF6D4BD8.toInt(), 0xFF8B5CF6.toInt()),
        intArrayOf(0xFF1D2B64.toInt(), 0xFF4C5FD5.toInt(), 0xFF7C9BFF.toInt()),
        intArrayOf(0xFF3A1C5E.toInt(), 0xFF8B5CF6.toInt(), 0xFFC084FC.toInt()),
        intArrayOf(0xFF123A4A.toInt(), 0xFF0E7490.toInt(), 0xFF22D3EE.toInt()),
        intArrayOf(0xFF4A1D2E.toInt(), 0xFFBE3A5A.toInt(), 0xFFF472B6.toInt()),
        intArrayOf(0xFF3F2A12.toInt(), 0xFFB45309.toInt(), 0xFFFBBF24.toInt()),
    )

    fun attach(context: Context, messenger: BinaryMessenger, initialControl: String?) {
        appContext = context.applicationContext
        if (!initialControl.isNullOrEmpty()) pendingControl = initialControl
        val sameMessenger = attachedMessenger === messenger
        if (!sameMessenger) {
            // 新引擎的新 messenger：Dart 侧尚未就绪，必须等 markDartReady
            dartReady = false
            attachedMessenger = messenger
        }
        if (!sameMessenger || channel == null) {
            val methodChannel = MethodChannel(messenger, CHANNEL)
            methodChannel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "updateState" -> {
                        // 收到 Dart 调用即证明 Dart 侧 handler 已注册
                        dartReady = true
                        val args = call.arguments
                        val ctx = appContext
                        if (args is Map<*, *> && ctx != null) {
                            mainHandler.post { applyState(ctx, args) }
                        }
                        result.success(null)
                    }
                    "consumePendingControl" -> {
                        dartReady = true
                        val control = pendingControl
                        pendingControl = null
                        result.success(control)
                    }
                    "markDartReady" -> {
                        dartReady = true
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
            channel = methodChannel
        }
        tickerDegraded = false
        val ctx = context.applicationContext
        refreshAll(ctx)
        updateTicker(ctx)
    }

    fun detach() {
        val ctx = appContext
        channel?.setMethodCallHandler(null)
        channel = null
        dartReady = false
        attachedMessenger = null
        tickerDegraded = false
        if (ctx != null) {
            try {
                refreshAll(ctx)
            } catch (_: Exception) {
            }
            // 引擎已退出：保留 applicationContext，让原生 ticker 降级为 5 秒慢刷新。
            updateTicker(ctx)
        }
    }

    /** 跟踪 FlutterEngine 生命周期：destroy 前清理通道/心跳并回写 playing=false。 */
    fun trackEngine(engine: FlutterEngine) {
        synchronized(trackedEngines) {
            if (trackedEngines.any { it === engine }) return
            trackedEngines.add(engine)
        }
        engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() {}

            override fun onEngineWillDestroy() {
                synchronized(trackedEngines) {
                    trackedEngines.removeAll { it === engine }
                }
                onEngineDestroyed()
            }
        })
    }

    fun onEngineDestroyed() {
        val ctx = appContext
        channel?.setMethodCallHandler(null)
        channel = null
        dartReady = false
        attachedMessenger = null
        stopTicker()
        if (ctx != null) {
            cancelWatchdog(ctx)
            ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean("playing", false)
                .apply()
            refreshAll(ctx)
        }
    }

    fun hasChannel(): Boolean = channel != null && dartReady

    /** 小部件按钮 → Flutter；引擎不在时交给后台宿主服务起播，失败才回退打开 App。 */
    fun dispatchControl(context: Context, control: String) {
        val ch = channel
        Log.i(TAG, "dispatchControl control=$control live=${ch != null && dartReady}")
        if (ch != null && dartReady) {
            mainHandler.post {
                if (channel !== ch || !dartReady) {
                    coldStartControl(context, control)
                    return@post
                }
                try {
                    ch.invokeMethod("onWidgetControl", control, object : MethodChannel.Result {
                        override fun success(result: Any?) {}

                        override fun error(
                            errorCode: String,
                            errorMessage: String?,
                            errorDetails: Any?,
                        ) {
                            Log.w(TAG, "flutter control error: $errorCode $errorMessage")
                            dartReady = false
                            coldStartControl(context, control)
                        }

                        override fun notImplemented() {
                            Log.w(TAG, "flutter onWidgetControl notImplemented")
                            dartReady = false
                            coldStartControl(context, control)
                        }
                    })
                } catch (e: Exception) {
                    Log.w(TAG, "invoke flutter control failed", e)
                    dartReady = false
                    coldStartControl(context, control)
                }
            }
            return
        }
        coldStartControl(context, control)
    }

    /** 冷启动路径：先存 pendingControl 并刷新渲染，再交给宿主服务；失败回退打开 App。 */
    private fun coldStartControl(context: Context, control: String) {
        val ctx = context.applicationContext
        pendingControl = control
        refreshAll(ctx)
        val started = try {
            WidgetPlaybackHostService.start(ctx, control)
        } catch (e: Exception) {
            Log.w(TAG, "widget host service start failed", e)
            false
        }
        if (!started) launchApp(ctx, control)
    }

    private fun launchApp(context: Context, control: String?) {
        val intent = Intent(context, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            if (!control.isNullOrEmpty()) putExtra(EXTRA_CONTROL, control)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        try {
            Log.i(TAG, "launchApp control=$control")
            context.startActivity(intent)
        } catch (e: Exception) {
            Log.w(TAG, "start activity from widget failed", e)
        }
    }

    private fun applyState(context: Context, args: Map<*, *>) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val hasTrack = args["has_track"] == true
        val title = args["title"] as? String ?: ""
        val lyric = args["lyric"] as? String ?: ""
        val playing = args["playing"] == true
        if (!prefs.contains("title") ||
            prefs.getBoolean("has_track", false) != hasTrack ||
            prefs.getString("title", null) != title ||
            prefs.getBoolean("playing", false) != playing
        ) {
            Log.i(TAG, "state sync has_track=$hasTrack playing=$playing title=$title")
        }
        if ((prefs.getString("lyric", "") ?: "") != lyric) {
            Log.i(TAG, "lyric sync line=${lyric.take(40)}")
        }
        prefs.edit()
            .putBoolean("has_track", hasTrack)
            .putString("title", title)
            .putString("artist", args["artist"] as? String ?: "")
            .putString("lyric", lyric)
            .putString("lyric_schedule", encodeSchedule(args["lyric_schedule"]))
            .putString("ext", args["ext"] as? String ?: "")
            .putBoolean("playing", playing)
            .putString("play_mode", args["play_mode"] as? String ?: "sequential")
            .putLong("position_ms", (args["position_ms"] as? Number)?.toLong() ?: 0L)
            .putLong("duration_ms", (args["duration_ms"] as? Number)?.toLong() ?: 0L)
            .putLong("synced_at_ms", SystemClock.elapsedRealtime())
            .apply()
        touchLease(context)
        refreshAll(context)
        updateTicker(context)
        if (hasTrack && playing) scheduleWatchdog(context) else cancelWatchdog(context)
    }

    private fun readState(context: Context): WidgetState {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return WidgetState(
            hasTrack = prefs.getBoolean("has_track", false),
            title = prefs.getString("title", null) ?: "本地曲库",
            artist = prefs.getString("artist", null) ?: "选择歌曲开始播放",
            lyric = prefs.getString("lyric", null) ?: "",
            lyricSchedule = decodeSchedule(prefs.getString("lyric_schedule", null)),
            ext = prefs.getString("ext", null) ?: "",
            playing = prefs.getBoolean("playing", false),
            playMode = prefs.getString("play_mode", null) ?: "sequential",
            positionMs = prefs.getLong("position_ms", 0L),
            durationMs = prefs.getLong("duration_ms", 0L),
            syncedAtMs = prefs.getLong("synced_at_ms", 0L),
        )
    }

    /** 在 Flutter 最后一次同步的基准上，用原生时钟推进播放位置与当前歌词句。 */
    private fun currentState(context: Context): WidgetState {
        val base = readState(context)
        val playing = base.playing && base.hasTrack && leaseFresh(context)
        var position = base.positionMs
        if (playing && base.syncedAtMs > 0L) {
            val elapsed = (SystemClock.elapsedRealtime() - base.syncedAtMs).coerceAtLeast(0L)
            position += elapsed
            if (base.durationMs > 0L) position = position.coerceAtMost(base.durationMs)
        }
        val lyric = if (base.hasTrack) {
            lyricAt(base.lyricSchedule, position) ?: base.lyric
        } else {
            base.lyric
        }
        if (position == base.positionMs && lyric == base.lyric && playing == base.playing) return base
        return base.copy(positionMs = position, lyric = lyric, playing = playing)
    }

    private fun lyricAt(schedule: List<LyricCue>, positionMs: Long): String? {
        if (schedule.isEmpty()) return null
        var current = ""
        for (cue in schedule) {
            if (cue.timeMs <= positionMs) {
                current = cue.text
            } else {
                break
            }
        }
        return current
    }

    private fun encodeSchedule(raw: Any?): String {
        if (raw !is List<*>) return "[]"
        val array = JSONArray()
        for (item in raw) {
            if (item !is Map<*, *>) continue
            val time = (item["t"] as? Number)?.toLong() ?: continue
            val text = item["s"] as? String ?: continue
            if (text.isEmpty()) continue
            val obj = JSONObject()
            obj.put("t", time)
            obj.put("s", text)
            array.put(obj)
        }
        return array.toString()
    }

    private fun decodeSchedule(raw: String?): List<LyricCue> {
        if (raw.isNullOrEmpty()) return emptyList()
        return try {
            val array = JSONArray(raw)
            val list = ArrayList<LyricCue>(array.length())
            for (i in 0 until array.length()) {
                val obj = array.optJSONObject(i) ?: continue
                val text = obj.optString("s", "")
                if (text.isEmpty()) continue
                list.add(LyricCue(obj.optLong("t", 0L), text))
            }
            list
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun tickerIntervalMs(): Long =
        if (channel != null && !tickerDegraded) TICK_FAST_MS else TICK_SLOW_MS

    /** 播放中启用原生 1 秒 ticker；无 Flutter 通道或异常时降级为 5 秒慢刷新。 */
    private fun updateTicker(context: Context) {
        val ctx = context.applicationContext
        appContext = ctx
        mainHandler.removeCallbacks(tickRunnable)
        val base = readState(ctx)
        if (!base.hasTrack || !base.playing) {
            tickerDegraded = false
            return
        }
        mainHandler.postDelayed(tickRunnable, tickerIntervalMs())
    }

    private fun stopTicker() {
        mainHandler.removeCallbacks(tickRunnable)
        tickerDegraded = false
    }

    private fun tick(context: Context) {
        try {
            val base = readState(context)
            if (!base.hasTrack || !base.playing) {
                stopTicker()
                cancelWatchdog(context)
                return
            }
            touchLease(context)
            scheduleWatchdog(context)
            val state = currentState(context)
            if (base.durationMs > 0L && state.positionMs >= base.durationMs) {
                // 播放到末尾：原生侧收起播放态，等待 Flutter 下次同步校正。
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .edit()
                    .putBoolean("playing", false)
                    .putLong("position_ms", base.durationMs)
                    .putLong("synced_at_ms", SystemClock.elapsedRealtime())
                    .apply()
                refreshAll(context)
                stopTicker()
                cancelWatchdog(context)
                return
            }
            if (state.lyric != base.lyric) {
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .edit()
                    .putString("lyric", state.lyric)
                    .apply()
            }
            refreshAll(context)
            mainHandler.removeCallbacks(tickRunnable)
            mainHandler.postDelayed(tickRunnable, tickerIntervalMs())
        } catch (e: Exception) {
            Log.w(TAG, "native ticker failed, degrade to slow refresh", e)
            tickerDegraded = true
            mainHandler.removeCallbacks(tickRunnable)
            mainHandler.postDelayed(tickRunnable, TICK_SLOW_MS)
        }
    }

    fun refreshAll(context: Context) {
        reconcile(context)
        val manager = AppWidgetManager.getInstance(context) ?: return
        val ids = manager.getAppWidgetIds(ComponentName(context, MusicWidgetProvider::class.java))
        if (ids == null || ids.isEmpty()) return
        val state = currentState(context)
        for (id in ids) {
            val options = manager.getAppWidgetOptions(id)
            manager.updateAppWidget(id, buildViews(context, options, state))
        }
    }

    /** 以当前进程身份写入/续期心跳（applyState 与 tick 调用）。 */
    private fun touchLease(context: Context) {
        context.getSharedPreferences(LEASE_PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(LEASE_KEY_TOKEN, processToken)
            .putLong(LEASE_KEY_HEARTBEAT, SystemClock.elapsedRealtime())
            .apply()
    }

    /** 租约有效 = owner_token 是当前进程且心跳未超过 LEASE_TTL_MS。 */
    private fun leaseFresh(context: Context): Boolean {
        val lease = context.getSharedPreferences(LEASE_PREFS_NAME, Context.MODE_PRIVATE)
        if (lease.getString(LEASE_KEY_TOKEN, null) != processToken) return false
        val heartbeat = lease.getLong(LEASE_KEY_HEARTBEAT, 0L)
        if (heartbeat <= 0L) return false
        val now = SystemClock.elapsedRealtime()
        return now >= heartbeat && now - heartbeat <= LEASE_TTL_MS
    }

    /** 仅 token 不匹配（旧进程残留）时安全写回 playing=false；同进程过期只影响渲染。 */
    fun reconcile(context: Context) {
        val ctx = context.applicationContext
        val prefs = ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (!prefs.getBoolean("playing", false)) return
        val lease = ctx.getSharedPreferences(LEASE_PREFS_NAME, Context.MODE_PRIVATE)
        if (lease.getString(LEASE_KEY_TOKEN, null) == processToken) return
        prefs.edit().putBoolean("playing", false).apply()
        stopTicker()
        cancelWatchdog(ctx)
    }

    /** Watchdog 触发：旧进程残留则清 playing；本进程且心跳新鲜则续挂；最后刷新渲染。 */
    fun onWatchdog(context: Context) {
        val ctx = context.applicationContext
        val prefs = ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (prefs.getBoolean("playing", false)) {
            val lease = ctx.getSharedPreferences(LEASE_PREFS_NAME, Context.MODE_PRIVATE)
            val owner = lease.getString(LEASE_KEY_TOKEN, null)
            if (owner != processToken) {
                prefs.edit().putBoolean("playing", false).apply()
                stopTicker()
                cancelWatchdog(ctx)
            } else if (leaseFresh(ctx)) {
                scheduleWatchdog(ctx)
            }
            // 同进程但心跳过期：只刷新渲染（冻结画面），等 tick/applyState 续期恢复
        }
        refreshAll(ctx)
    }

    /** 小部件被移除（onDisabled/onDeleted）：停止 ticker 与 watchdog。 */
    fun onWidgetsDisabled(context: Context) {
        stopTicker()
        cancelWatchdog(context)
    }

    private fun watchdogPendingIntent(context: Context): PendingIntent {
        val intent = Intent(context, MusicWidgetProvider::class.java).apply {
            action = ACTION_WATCHDOG
        }
        return PendingIntent.getBroadcast(
            context,
            WATCHDOG_REQUEST_CODE,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /** 播放中挂单次 watchdog（setAndAllowWhileIdle，不需要精确闹钟权限）。 */
    private fun scheduleWatchdog(context: Context) {
        val alarm = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        try {
            alarm.setAndAllowWhileIdle(
                AlarmManager.ELAPSED_REALTIME_WAKEUP,
                SystemClock.elapsedRealtime() + WATCHDOG_INTERVAL_MS,
                watchdogPendingIntent(context),
            )
        } catch (e: Exception) {
            Log.w(TAG, "schedule watchdog failed", e)
        }
    }

    private fun cancelWatchdog(context: Context?) {
        val ctx = context ?: return
        val alarm = ctx.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        try {
            val pendingIntent = watchdogPendingIntent(ctx)
            alarm.cancel(pendingIntent)
            pendingIntent.cancel()
        } catch (e: Exception) {
            Log.w(TAG, "cancel watchdog failed", e)
        }
    }

    private fun buildViews(context: Context, options: Bundle?, state: WidgetState): RemoteViews {
        val views = RemoteViews(context.packageName, R.layout.widget_music)
        views.setImageViewBitmap(R.id.widget_cover, buildCover(context, state))
        views.setTextViewText(R.id.widget_title, state.title.ifEmpty { "本地曲库" })
        val showLyric = state.hasTrack && state.lyric.isNotEmpty()
        views.setTextViewText(
            R.id.widget_artist,
            if (showLyric) {
                state.lyric
            } else {
                state.artist.ifEmpty { if (state.hasTrack) "未知歌手" else "选择歌曲开始播放" }
            },
        )
        views.setTextColor(
            R.id.widget_artist,
            if (showLyric) 0xFFE5E7EB.toInt() else 0xFF9CA3AF.toInt(),
        )
        if (state.hasTrack && state.ext.isNotEmpty()) {
            views.setViewVisibility(R.id.widget_badge, View.VISIBLE)
            views.setTextViewText(R.id.widget_badge, state.ext.uppercase())
        } else {
            views.setViewVisibility(R.id.widget_badge, View.GONE)
        }
        val contentWidthPx = dp(context, contentWidthDp(options).toFloat())
        views.setImageViewBitmap(R.id.widget_progress, buildProgress(context, contentWidthPx, state))
        views.setTextViewText(
            R.id.widget_time,
            if (state.hasTrack) formatTime(state.positionMs) else "--:--",
        )
        views.setImageViewResource(
            R.id.widget_play_icon,
            if (state.playing) R.drawable.ic_widget_pause else R.drawable.ic_widget_play,
        )
        views.setImageViewResource(
            R.id.widget_mode_icon,
            when (state.playMode) {
                "shuffle" -> R.drawable.ic_widget_mode_shuffle
                "loopOne" -> R.drawable.ic_widget_mode_repeat_one
                else -> R.drawable.ic_widget_mode_sequential
            },
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val playDp = playButtonSizeDp(options)
            val paddingPx = dp(context, Math.round(playDp * 0.195f).toFloat())
            views.setViewLayoutWidth(
                R.id.widget_play_icon,
                playDp.toFloat(),
                TypedValue.COMPLEX_UNIT_DIP,
            )
            views.setViewLayoutHeight(
                R.id.widget_play_icon,
                playDp.toFloat(),
                TypedValue.COMPLEX_UNIT_DIP,
            )
            views.setViewPadding(R.id.widget_play_icon, paddingPx, paddingPx, paddingPx, paddingPx)
        }

        val openPending = openPendingIntent(context)
        views.setOnClickPendingIntent(R.id.widget_cover, openPending)
        views.setOnClickPendingIntent(R.id.widget_title, openPending)
        views.setOnClickPendingIntent(R.id.widget_artist, openPending)
        views.setOnClickPendingIntent(R.id.widget_list, openPending)
        if (state.hasTrack) {
            views.setOnClickPendingIntent(R.id.widget_prev, controlPending(context, 101, "prev"))
            views.setOnClickPendingIntent(R.id.widget_play, controlPending(context, 102, "toggle"))
            views.setOnClickPendingIntent(R.id.widget_next, controlPending(context, 103, "next"))
            views.setOnClickPendingIntent(R.id.widget_mode, controlPending(context, 104, "mode"))
        } else {
            views.setOnClickPendingIntent(R.id.widget_prev, openPending)
            views.setOnClickPendingIntent(R.id.widget_play, openPending)
            views.setOnClickPendingIntent(R.id.widget_next, openPending)
            views.setOnClickPendingIntent(R.id.widget_mode, openPending)
        }
        return views
    }

    private fun openPendingIntent(context: Context): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        return PendingIntent.getActivity(
            context,
            100,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /**
     * 控制按钮通过 PendingIntent.getActivity 拉起透明 trampoline Activity，
     * 由它在 onResume（进程处于前台）时再启动宿主前台服务。
     *
     * 不能直接用 PendingIntent.getForegroundService：Android 12+ 会以
     * "Background start not allowed" 拒绝后台（widget PendingIntent 同样）启动 FGS，
     * 导致点击完全无反应。走 Activity 既不受后台启动限制，也不需要显示 App 界面。
     */
    private fun controlPending(context: Context, requestCode: Int, control: String): PendingIntent {
        val intent = Intent(context, WidgetControlActivity::class.java).apply {
            putExtra(EXTRA_CONTROL, control)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_NO_ANIMATION or
                Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
        }
        return PendingIntent.getActivity(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun contentWidthDp(options: Bundle?): Int {
        val widgetWidthDp = options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 0) ?: 0
        val total = if (widgetWidthDp > 0) widgetWidthDp else 338
        // 左右 padding 20 + cover 58 + marginStart 10 + 右侧播放列 48 = 136
        return (total - 136).coerceAtLeast(120)
    }

    /** 播放按钮直径（dp）：min/max 高度取大值，0 时默认 72dp；height 48..140 → D 30..44。 */
    private fun playButtonSizeDp(options: Bundle?): Int {
        val maxHeight = options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT, 0) ?: 0
        val minHeight = options?.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 0) ?: 0
        val rawHeight = max(maxHeight, minHeight)
        val heightDp = if (rawHeight > 0) rawHeight.coerceIn(48, 140) else 72
        return Math.round(heightDp * 0.5f).coerceIn(30, 44)
    }

    private fun dp(context: Context, value: Float): Int =
        (value * context.resources.displayMetrics.density + 0.5f).toInt()

    private fun formatTime(ms: Long): String {
        val total = (ms.coerceAtLeast(0L) / 1000).toInt()
        val hours = total / 3600
        val minutes = (total % 3600) / 60
        val seconds = total % 60
        return if (hours > 0) {
            String.format("%d:%02d:%02d", hours, minutes, seconds)
        } else {
            String.format("%d:%02d", minutes, seconds)
        }
    }

    private fun buildCover(context: Context, state: WidgetState): Bitmap {
        val size = dp(context, 58f).coerceAtLeast(96)
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val rect = RectF(0f, 0f, size.toFloat(), size.toFloat())
        val radius = size * 0.235f
        val clipPath = Path().apply {
            addRoundRect(rect, radius, radius, Path.Direction.CW)
        }
        canvas.save()
        canvas.clipPath(clipPath)

        val palette: IntArray
        val glyph: String
        val glyphColor: Int
        if (state.hasTrack) {
            val key = state.title + "|" + state.artist
            palette = coverPalettes[Math.floorMod(key.hashCode(), coverPalettes.size)]
            glyph = firstGlyph(state.title.ifEmpty { "樂" })
            glyphColor = Color.argb(242, 243, 244, 246)
        } else {
            palette = intArrayOf(0xFF2C2538.toInt(), 0xFF1A1721.toInt(), 0xFF121116.toInt())
            glyph = "樂"
            glyphColor = 0xFFD2A955.toInt()
        }

        val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = LinearGradient(
                0f, 0f, size.toFloat(), size.toFloat(),
                palette, floatArrayOf(0f, 0.55f, 1f), Shader.TileMode.CLAMP,
            )
        }
        canvas.drawRect(rect, bgPaint)

        val highlightPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = RadialGradient(
                size * 0.22f, size * 0.12f, size * 0.62f,
                Color.argb(46, 255, 255, 255), Color.TRANSPARENT, Shader.TileMode.CLAMP,
            )
        }
        canvas.drawRect(rect, highlightPaint)

        val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = glyphColor
            textSize = size * 0.48f
            typeface = Typeface.create(Typeface.SERIF, Typeface.BOLD)
            textAlign = Paint.Align.CENTER
            setShadowLayer(size * 0.03f, 0f, size * 0.022f, Color.argb(90, 0, 0, 0))
        }
        val metrics = textPaint.fontMetrics
        val baseline = size / 2f - (metrics.ascent + metrics.descent) / 2f
        canvas.drawText(glyph, size / 2f, baseline, textPaint)
        canvas.restore()

        val borderStroke = size * 0.016f
        val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = borderStroke
            color = if (state.hasTrack) {
                Color.argb(26, 255, 255, 255)
            } else {
                Color.argb(96, 210, 169, 85)
            }
        }
        val borderRect = RectF(
            borderStroke / 2f, borderStroke / 2f,
            size - borderStroke / 2f, size - borderStroke / 2f,
        )
        canvas.drawRoundRect(borderRect, radius, radius, borderPaint)
        return bitmap
    }

    private fun firstGlyph(text: String): String {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return "樂"
        var index = 0
        while (index < trimmed.length) {
            val codePoint = trimmed.codePointAt(index)
            if (Character.isLetterOrDigit(codePoint)) {
                return String(Character.toChars(codePoint))
            }
            index += Character.charCount(codePoint)
        }
        val fallback = trimmed.codePointAt(0)
        return String(Character.toChars(fallback))
    }

    private fun buildProgress(context: Context, widthPx: Int, state: WidgetState): Bitmap {
        val height = dp(context, 7f).coerceAtLeast(14)
        val width = max(widthPx, dp(context, 120f))
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val centerY = height / 2f
        val dotRadius = height * 0.31f
        val trackHeight = height * 0.30f
        val start = dotRadius + 1f
        val end = width - dotRadius - 1f

        val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFF2A3142.toInt() }
        canvas.drawRoundRect(
            RectF(start, centerY - trackHeight / 2f, end, centerY + trackHeight / 2f),
            trackHeight / 2f, trackHeight / 2f, trackPaint,
        )

        val fraction = if (state.durationMs > 0L) {
            (state.positionMs.toFloat() / state.durationMs.toFloat()).coerceIn(0f, 1f)
        } else {
            0f
        }
        val dotX = start + (end - start) * fraction
        if (state.hasTrack && fraction > 0.001f) {
            val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                shader = LinearGradient(
                    start, 0f, end, 0f,
                    intArrayOf(0xFF8B5CF6.toInt(), 0xFF22D3EE.toInt()),
                    null, Shader.TileMode.CLAMP,
                )
            }
            canvas.drawRoundRect(
                RectF(start, centerY - trackHeight / 2f, dotX, centerY + trackHeight / 2f),
                trackHeight / 2f, trackHeight / 2f, fillPaint,
            )
        }
        if (state.hasTrack) {
            val glowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                shader = RadialGradient(
                    dotX, centerY, dotRadius * 1.8f,
                    Color.argb(110, 34, 211, 238), Color.TRANSPARENT, Shader.TileMode.CLAMP,
                )
            }
            canvas.drawCircle(dotX, centerY, dotRadius * 1.8f, glowPaint)
            val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
            canvas.drawCircle(dotX, centerY, dotRadius, dotPaint)
        }
        return bitmap
    }
}
