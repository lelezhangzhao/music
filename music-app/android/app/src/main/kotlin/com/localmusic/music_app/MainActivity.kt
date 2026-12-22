package com.localmusic.music_app

import android.content.Intent
import android.os.Bundle
import android.view.WindowManager
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : AudioServiceActivity() {
    private var initialWidgetControl: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        initialWidgetControl = intent?.getStringExtra(WidgetBridge.EXTRA_CONTROL)
        intent?.removeExtra(WidgetBridge.EXTRA_CONTROL)
        super.onCreate(savedInstanceState)
        // App 打开期间保持屏幕常亮（窗口退到后台后系统自动恢复熄屏策略）
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        WidgetBridge.trackEngine(flutterEngine)
        WidgetBridge.attach(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
            initialWidgetControl,
        )
        StorageBridge.attach(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        StreamServiceBridge.attach(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        AudioRouteBridge.attach(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        UpdateBridge.attach(
            applicationContext,
            flutterEngine.dartExecutor.binaryMessenger,
        )
        NotificationPermissionBridge.attach(
            applicationContext,
            this,
            flutterEngine.dartExecutor.binaryMessenger,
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
        // audio_service 的共享 FlutterEngine 在 Activity 销毁后仍由前台服务保活，
        // 其余桥保持注册，后台播放时小部件按钮、断蓝牙自动暂停等控制仍可用。
        NotificationPermissionBridge.clearActivity()
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
