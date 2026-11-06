package dev.bandu.bandu_reader

import android.app.Activity
import android.view.KeyEvent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** No audio permissions or volume writes. Disabled until the reader opts in. */
class VolumeKeysBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "dev.bandu/volume_pages")
    private var enabled = false
    private var resumed = false
    private val consumed = HashSet<Int>()
    init {
        channel.setMethodCallHandler { call, reply ->
            if (call.method != "setEnabled") reply.notImplemented()
            else { enabled = call.argument<Boolean>("enabled") == true; reply.success(null) }
        }
    }
    fun setResumed(value: Boolean) {
        resumed = value
        if (!value) { enabled = false; consumed.clear() }
    }
    fun dispatch(event: KeyEvent): Boolean {
        val code = event.keyCode
        if (code != KeyEvent.KEYCODE_VOLUME_UP && code != KeyEvent.KEYCODE_VOLUME_DOWN) return false
        if (event.action == KeyEvent.ACTION_UP) return consumed.remove(code)
        if (event.action != KeyEvent.ACTION_DOWN) return false
        if (consumed.contains(code)) return true
        if (!enabled || !resumed || !activity.hasWindowFocus() || activity.isFinishing) return false
        // A held key generates one page turn. Its repeats/up stay paired even
        // if the Dart route disables the reader before the key is released.
        consumed.add(code)
        if (event.repeatCount == 0) {
            channel.invokeMethod("turn", if (code == KeyEvent.KEYCODE_VOLUME_DOWN) 1 else -1)
        }
        return true
    }
    fun dispose() { enabled = false; consumed.clear(); channel.setMethodCallHandler(null) }
}
