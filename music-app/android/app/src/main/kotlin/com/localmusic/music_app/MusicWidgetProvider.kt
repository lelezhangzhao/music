package com.localmusic.music_app

import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.util.Log

/** 4×1 桌面小部件入口：接收系统更新与按钮控制广播。 */
class MusicWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        WidgetBridge.refreshAll(context)
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: Bundle,
    ) {
        super.onAppWidgetOptionsChanged(context, appWidgetManager, appWidgetId, newOptions)
        WidgetBridge.refreshAll(context)
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == WidgetBridge.ACTION_CONTROL) {
            val control = intent.getStringExtra(WidgetBridge.EXTRA_CONTROL)
            if (!control.isNullOrEmpty()) {
                Log.i(WidgetBridge.TAG, "control broadcast: $control")
                WidgetBridge.dispatchControl(context.applicationContext, control)
            }
            return
        }
        super.onReceive(context, intent)
    }
}
