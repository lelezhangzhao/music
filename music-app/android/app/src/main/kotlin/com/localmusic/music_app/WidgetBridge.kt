package com.localmusic.music_app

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
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.View
import android.widget.RemoteViews
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.max

/** Flutter 与桌面 4×1 小部件之间的桥：状态同步、事件转发与 RemoteViews 渲染。 */
object WidgetBridge {
    const val CHANNEL = "com.localmusic.music_app/widget"
    const val ACTION_CONTROL = "com.localmusic.music_app.WIDGET_CONTROL"
    const val EXTRA_CONTROL = "widget_control"
    private const val PREFS_NAME = "music_widget_state"
    const val TAG = "MusicWidget"
    private const val TICK_FAST_MS = 1000L
    private const val TICK_SLOW_MS = 5000L

    private var appContext: Context? = null
    private var channel: MethodChannel? = null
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
        val methodChannel = MethodChannel(messenger, CHANNEL)
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "updateState" -> {
                    val args = call.arguments
                    val ctx = appContext
                    if (args is Map<*, *> && ctx != null) {
                        mainHandler.post { applyState(ctx, args) }
                    }
                    result.success(null)
                }
                "consumePendingControl" -> {
                    val control = pendingControl
                    pendingControl = null
                    result.success(control)
                }
                else -> result.notImplemented()
            }
        }
        channel = methodChannel
        tickerDegraded = false
        val ctx = context.applicationContext
        refreshAll(ctx)
        updateTicker(ctx)
    }

    fun detach() {
        val ctx = appContext
        channel?.setMethodCallHandler(null)
        channel = null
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

    fun hasChannel(): Boolean = channel != null

    /** 小部件按钮 → Flutter；引擎不在时落到待处理指令，由 MainActivity 冷启动后消费。 */
    fun dispatchControl(context: Context, control: String) {
        val ch = channel
        Log.i(TAG, "dispatchControl control=$control live=${ch != null}")
        if (ch != null) {
            mainHandler.post {
                try {
                    ch.invokeMethod("onWidgetControl", control)
                } catch (e: Exception) {
                    Log.w(TAG, "invoke flutter control failed", e)
                }
            }
            return
        }
        // 引擎不在：先把按钮切到 Activity PendingIntent，再尝试唤起 App。
        // 若本次启动被系统 BAL 拦截，用户下一次点击也能直接走 Activity PendingIntent 成功拉起。
        refreshAll(context)
        launchApp(context, control)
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
        refreshAll(context)
        updateTicker(context)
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
        var position = base.positionMs
        if (base.hasTrack && base.playing && base.syncedAtMs > 0L) {
            val elapsed = (SystemClock.elapsedRealtime() - base.syncedAtMs).coerceAtLeast(0L)
            position += elapsed
            if (base.durationMs > 0L) position = position.coerceAtMost(base.durationMs)
        }
        val lyric = if (base.hasTrack) {
            lyricAt(base.lyricSchedule, position) ?: base.lyric
        } else {
            base.lyric
        }
        if (position == base.positionMs && lyric == base.lyric) return base
        return base.copy(positionMs = position, lyric = lyric)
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
                return
            }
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
        val manager = AppWidgetManager.getInstance(context) ?: return
        val ids = manager.getAppWidgetIds(ComponentName(context, MusicWidgetProvider::class.java))
        if (ids == null || ids.isEmpty()) return
        val state = currentState(context)
        for (id in ids) {
            val options = manager.getAppWidgetOptions(id)
            manager.updateAppWidget(id, buildViews(context, options, state))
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

        val openPending = openPendingIntent(context)
        val live = hasChannel()
        views.setOnClickPendingIntent(R.id.widget_cover, openPending)
        views.setOnClickPendingIntent(R.id.widget_title, openPending)
        views.setOnClickPendingIntent(R.id.widget_artist, openPending)
        views.setOnClickPendingIntent(R.id.widget_list, openPending)
        if (state.hasTrack) {
            views.setOnClickPendingIntent(R.id.widget_prev, controlPending(context, 101, "prev", live))
            views.setOnClickPendingIntent(R.id.widget_play, controlPending(context, 102, "toggle", live))
            views.setOnClickPendingIntent(R.id.widget_next, controlPending(context, 103, "next", live))
            views.setOnClickPendingIntent(R.id.widget_mode, controlPending(context, 104, "mode", live))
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

    private fun controlPending(
        context: Context,
        requestCode: Int,
        control: String,
        live: Boolean,
    ): PendingIntent {
        if (live) {
            // Flutter 引擎存活：静默控制播放，不把 App 拉到前台
            val intent = Intent(context, MusicWidgetProvider::class.java).apply {
                action = ACTION_CONTROL
                putExtra(EXTRA_CONTROL, control)
            }
            return PendingIntent.getBroadcast(
                context,
                requestCode,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        // 引擎未运行：直接走 Activity PendingIntent 唤起 App（桌面点击不受后台启动限制）
        val intent = Intent(context, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            putExtra(EXTRA_CONTROL, control)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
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
        return (total - 88).coerceAtLeast(140)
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
