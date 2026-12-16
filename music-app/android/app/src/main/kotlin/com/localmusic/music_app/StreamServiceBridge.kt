package com.localmusic.music_app

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** 控制「流代理后台保活」前台服务（Poweramp 等外部播放器访问 127.0.0.1 流代理时需要）。 */
object StreamServiceBridge {
    private const val CHANNEL = "com.localmusic.music_app/stream_service"

    private var appContext: Context? = null
    private var channel: MethodChannel? = null

    fun attach(context: Context, messenger: BinaryMessenger) {
        appContext = context.applicationContext
        val methodChannel = MethodChannel(messenger, CHANNEL)
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    appContext?.let { StreamKeepAliveService.start(it) }
                    result.success(true)
                }
                "stop" -> {
                    appContext?.let { StreamKeepAliveService.stop(it) }
                    result.success(true)
                }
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
}
