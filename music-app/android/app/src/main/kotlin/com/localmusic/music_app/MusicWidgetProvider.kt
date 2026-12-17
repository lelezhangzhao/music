package com.localmusic.music_app

import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.util.Log

/** 4×1 桌面小部件入口：接收系统更新、按钮控制广播与 watchdog 广播。 */
class MusicWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        val appContext = context.applicationContext
        WidgetBridge.reconcile(appContext)
        WidgetBridge.refreshAll(appContext)
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: Bundle,
    ) {
        super.onAppWidgetOptionsChanged(context, appWidgetManager, appWidgetId, newOptions)
        WidgetBridge.refreshAll(context.applicationContext)
    }

    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        super.onDeleted(context, appWidgetIds)
        val manager = AppWidgetManager.getInstance(context)
        val remaining = manager?.getAppWidgetIds(
            ComponentName(context, MusicWidgetProvider::class.java),
        )
        if (remaining == null || remaining.isEmpty()) {
            WidgetBridge.onWidgetsDisabled(context.applicationContext)
        }
    }

    override fun onDisabled(context: Context) {
        super.onDisabled(context)
        WidgetBridge.onWidgetsDisabled(context.applicationContext)
    }

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            WidgetBridge.ACTION_CONTROL -> {
                val control = intent.getStringExtra(WidgetBridge.EXTRA_CONTROL)
                if (!control.isNullOrEmpty()) {
                    Log.i(WidgetBridge.TAG, "control broadcast: $control")
                    WidgetBridge.dispatchControl(context.applicationContext, control)
                }
                return
            }
            WidgetBridge.ACTION_WATCHDOG -> {
                Log.i(WidgetBridge.TAG, "watchdog broadcast")
                WidgetBridge.onWatchdog(context.applicationContext)
                return
            }
        }
        super.onReceive(context, intent)
    }
}
