package dev.retransmit.docker_mobile

import android.app.Activity
import android.os.Build
import android.view.WindowManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** What the app needs from Android and no package gives in the way it is needed. */
class PhoneChannel(private val activity: Activity, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    init {
        MethodChannel(messenger, "docker_mobile/phone").setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hideInRecents" -> result.success(hideInRecents(call.arguments as Boolean))
            else -> result.notImplemented()
        }
    }

    /** Returns whether that blocks screenshots too: before Android 13 there is one switch for both. */
    private fun hideInRecents(hide: Boolean): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            activity.setRecentsScreenshotEnabled(!hide)
            return false
        }
        if (hide) {
            activity.window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
        return hide
    }
}
