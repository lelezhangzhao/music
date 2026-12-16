package com.localmusic.music_app

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var initialWidgetControl: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        initialWidgetControl = intent?.getStringExtra(WidgetBridge.EXTRA_CONTROL)
        intent?.removeExtra(WidgetBridge.EXTRA_CONTROL)
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        WidgetBridge.attach(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
            initialWidgetControl,
        )
        initialWidgetControl = null
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val control = intent.getStringExtra(WidgetBridge.EXTRA_CONTROL)
        if (!control.isNullOrEmpty()) {
            intent.removeExtra(WidgetBridge.EXTRA_CONTROL)
            WidgetBridge.dispatchControl(applicationContext, control)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        WidgetBridge.detach()
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
