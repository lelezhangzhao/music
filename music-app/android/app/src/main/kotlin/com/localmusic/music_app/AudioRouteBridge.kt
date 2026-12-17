package com.localmusic.music_app

import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 音频输出路由桥：监听蓝牙设备连接/断开，向 Flutter 推送状态变化。
 *
 * 不申请任何额外权限：getDevices(GET_DEVICES_OUTPUTS) 与 isMusicActive() 均无需权限。
 * 设备变化做 350ms 防抖，且只在蓝牙状态真正变化时回调；start 时只记录基线不推送。
 */
object AudioRouteBridge {
    private const val CHANNEL = "com.localmusic.music_app/audio_route"
    private const val DEBOUNCE_MS = 350L

    private var channel: MethodChannel? = null
    private var audioManager: AudioManager? = null
    private var handler: Handler? = null
    private var listening = false
    private var lastBluetooth: Boolean? = null

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
            scheduleCheck()
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
            scheduleCheck()
        }
    }

    private val debounceRunnable = Runnable {
        val ctx = audioManager ?: return@Runnable
        val bluetooth = isBluetoothConnected(ctx)
        val previous = lastBluetooth
        lastBluetooth = bluetooth
        if (previous != null && previous != bluetooth) {
            val payload = mapOf(
                "bluetooth" to bluetooth,
                "types" to bluetoothTypes(ctx),
                "musicActive" to isMusicActive(ctx),
            )
            try {
                channel?.invokeMethod("onRouteChanged", payload)
            } catch (_: Exception) {
            }
        }
    }

    fun attach(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        audioManager = app.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        handler = Handler(Looper.getMainLooper())
        val methodChannel = MethodChannel(messenger, CHANNEL)
        methodChannel.setMethodCallHandler { call, result ->
            val ctx = audioManager
            when (call.method) {
                "start" -> {
                    if (ctx != null) {
                        startListening(ctx)
                        result.success(stateMap(ctx, lastBluetooth ?: isBluetoothConnected(ctx)))
                    } else {
                        result.success(emptyStateMap())
                    }
                }
                "getState" -> {
                    if (ctx != null) {
                        result.success(stateMap(ctx, isBluetoothConnected(ctx)))
                    } else {
                        result.success(emptyStateMap())
                    }
                }
                "stop" -> {
                    stopListening()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        channel = methodChannel
    }

    fun detach() {
        stopListening()
        channel?.setMethodCallHandler(null)
        channel = null
        handler = null
        audioManager = null
    }

    private fun startListening(manager: AudioManager) {
        if (listening) return
        listening = true
        lastBluetooth = isBluetoothConnected(manager)
        try {
            manager.registerAudioDeviceCallback(deviceCallback, handler)
        } catch (_: Exception) {
            listening = false
        }
    }

    private fun stopListening() {
        val manager = audioManager
        val h = handler
        if (h != null) h.removeCallbacks(debounceRunnable)
        if (listening && manager != null) {
            try {
                manager.unregisterAudioDeviceCallback(deviceCallback)
            } catch (_: Exception) {
            }
        }
        listening = false
        lastBluetooth = null
    }

    private fun scheduleCheck() {
        val h = handler ?: return
        h.removeCallbacks(debounceRunnable)
        h.postDelayed(debounceRunnable, DEBOUNCE_MS)
    }

    private fun isBluetoothType(type: Int): Boolean {
        return when (type) {
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_HEARING_AID,
            26, // AudioDeviceInfo.TYPE_BLE_HEADSET (API 31)
            27, // AudioDeviceInfo.TYPE_BLE_SPEAKER (API 31)
            -> true
            else -> false
        }
    }

    private fun bluetoothTypes(manager: AudioManager): List<Int> {
        val devices = try {
            manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        } catch (_: Exception) {
            emptyArray()
        }
        val types = ArrayList<Int>()
        for (device in devices) {
            if (isBluetoothType(device.type) && !types.contains(device.type)) {
                types.add(device.type)
            }
        }
        return types
    }

    private fun isBluetoothConnected(manager: AudioManager): Boolean = bluetoothTypes(manager).isNotEmpty()

    private fun isMusicActive(manager: AudioManager): Boolean {
        return try {
            manager.isMusicActive
        } catch (_: Exception) {
            false
        }
    }

    private fun stateMap(manager: AudioManager, bluetooth: Boolean): Map<String, Any> {
        return mapOf(
            "bluetooth" to bluetooth,
            "types" to bluetoothTypes(manager),
            "musicActive" to isMusicActive(manager),
        )
    }

    private fun emptyStateMap(): Map<String, Any> {
        return mapOf(
            "bluetooth" to false,
            "types" to emptyList<Int>(),
            "musicActive" to false,
        )
    }
}
