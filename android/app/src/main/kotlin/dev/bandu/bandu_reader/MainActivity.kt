package dev.bandu.bandu_reader

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.BinaryMessenger
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.app.Activity
import android.content.Intent
import android.view.KeyEvent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import java.io.File
import java.io.Closeable
import java.lang.ref.WeakReference
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.Executors
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : FlutterActivity() {
    private var files: FileExportBridge? = null
    private var secureChannel: MethodChannel? = null
    private var bindingGeneration = 0L
    private var comicFolders: ComicFolderBridge? = null
    private var volumeKeys: VolumeKeysBridge? = null
    private var shelfFileDrop: ShelfFileDropBridge? = null
    private var readerSystemUi: MethodChannel? = null
    private var readerImmersive = false
    private var readerResumed = false

    override fun onResume() {
        super.onResume()
        readerResumed = true
        volumeKeys?.setResumed(true)
        applyReaderSystemBars()
    }
    override fun onPause() {
        readerResumed = false
        applyReaderSystemBars()
        volumeKeys?.setResumed(false)
        super.onPause()
    }
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) applyReaderSystemBars()
    }
    @Suppress("DEPRECATION")
    private fun applyReaderSystemBars() {
        val hide = readerImmersive && readerResumed
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.insetsController?.let { controller ->
                controller.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                if (hide) controller.hide(WindowInsets.Type.systemBars())
                else controller.show(WindowInsets.Type.systemBars())
            }
        } else {
            val layout = View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
            window.decorView.systemUiVisibility = if (hide) layout or
                View.SYSTEM_UI_FLAG_FULLSCREEN or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY else layout
        }
    }
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (volumeKeys?.dispatch(event) == true) return true
        return super.dispatchKeyEvent(event)
    }
    private fun disposeNativeBindings() {
        bindingGeneration++
        val oldReaderUi = readerSystemUi
        val oldSecure = secureChannel
        val oldVolume = volumeKeys
        val oldComic = comicFolders
        val oldFiles = files
        val oldShelfDrop = shelfFileDrop
        readerSystemUi = null
        secureChannel = null
        volumeKeys = null
        comicFolders = null
        files = null
        shelfFileDrop = null
        readerImmersive = false
        try { applyReaderSystemBars() } catch (_: Exception) {}
        try { oldReaderUi?.setMethodCallHandler(null) } catch (_: Exception) {}
        try { oldSecure?.setMethodCallHandler(null) } catch (_: Exception) {}
        try { oldVolume?.dispose() } catch (_: Exception) {}
        try { oldComic?.dispose() } catch (_: Exception) {}
        try { oldFiles?.dispose() } catch (_: Exception) {}
        try { oldShelfDrop?.dispose() } catch (_: Exception) {}
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        try { disposeNativeBindings() } finally { super.cleanUpFlutterEngine(flutterEngine) }
    }

    @Deprecated("Uses Flutter's activity result forwarding")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (comicFolders?.onResult(requestCode, resultCode, data) == true) return
        if (files?.onResult(requestCode, resultCode, data) == true) return
        if (ownsSafRequestCode(requestCode)) return
        super.onActivityResult(requestCode, resultCode, data)
    }
    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey("bandu-api-v1", null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder("bandu-api-v1",
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        }.generateKey()
    }
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        disposeNativeBindings()
        super.configureFlutterEngine(flutterEngine)
        volumeKeys = VolumeKeysBridge(this, flutterEngine.dartExecutor.binaryMessenger).also { it.setResumed(readerResumed) }
        comicFolders = ComicFolderBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        files = FileExportBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        shelfFileDrop = ShelfFileDropBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        val generation = bindingGeneration
        readerSystemUi = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.bandu/reader-system-ui").apply {
            setMethodCallHandler { call, result ->
                if (call.method != "setImmersive") { result.notImplemented(); return@setMethodCallHandler }
                val requested = call.arguments as? Boolean
                if (requested == null) { result.error("reader_system_ui", "Expected a boolean", null); return@setMethodCallHandler }
                readerImmersive = requested
                applyReaderSystemBars()
                // The controller is only available after decor attachment.
                window.decorView.post {
                    if (generation == bindingGeneration && readerSystemUi != null) applyReaderSystemBars()
                }
                result.success(null)
            }
        }
        secureChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.bandu/secure")
        secureChannel?.setMethodCallHandler { call, result ->
                try {
                    val value = call.arguments as? String ?: error("Invalid input")
                    require(value.length <= 32768)
                    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                    when (call.method) {
                        "encrypt" -> {
                            cipher.init(Cipher.ENCRYPT_MODE, key())
                            val bytes = cipher.iv + cipher.doFinal(value.toByteArray(Charsets.UTF_8))
                            result.success("android1:" + Base64.encodeToString(bytes, Base64.NO_WRAP))
                        }
                        "decrypt" -> {
                            require(value.startsWith("android1:"))
                            val bytes = Base64.decode(value.removePrefix("android1:"), Base64.NO_WRAP)
                            require(bytes.size >= 28)
                            cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes.copyOfRange(0,12)))
                            result.success(String(cipher.doFinal(bytes.copyOfRange(12,bytes.size)), Charsets.UTF_8))
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) { result.error("secure", "System encryption failed", null) }
            }
    }
}

/** A per-engine export owner. Background work never holds its Activity strongly. */
private class FileExportBridge(owner: Activity, messenger: BinaryMessenger) {
    private val activity = WeakReference(owner)
    private val resolver = owner.applicationContext.contentResolver
    private val privateRoot = File(owner.applicationInfo.dataDir).canonicalPath + File.separator
    private val channel = MethodChannel(messenger, "dev.bandu/files")
    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val lock = Any()
    private var disposed = false
    private var picker: Export? = null
    private var operation: Export? = null
    private class Export(val source: File, val request: Int, var reply: MethodChannel.Result?) {
        val io = SafIoOperation()
        @Volatile var destination: android.net.Uri? = null
        val deletionScheduled = AtomicBoolean(false)
    }

    init {
        channel.setMethodCallHandler { call, reply ->
            if (synchronized(lock) { disposed }) return@setMethodCallHandler
            if (call.method != "export") { reply.notImplemented(); return@setMethodCallHandler }
            if (synchronized(lock) { picker != null || operation != null }) {
                reply.error("busy", "An export is pending", null)
                return@setMethodCallHandler
            }
            var work: Export? = null
            try {
                val source = File(call.argument<String>("path") ?: error("Missing source")).canonicalFile
                require(source.path.startsWith(privateRoot) && source.isFile)
                val name = call.argument<String>("name") ?: source.name
                require(name == File(name).name && name.length <= 200)
                val mime = when (source.extension) { "md" -> "text/markdown"; "json" -> "application/json"; else -> "application/octet-stream" }
                val pending = Export(source, nextSafRequestCode(), reply)
                work = pending
                synchronized(lock) { check(!disposed && picker == null && operation == null); picker = pending }
                val current = activity.get() ?: error("Activity detached")
                current.startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = mime
                    putExtra(Intent.EXTRA_TITLE, name)
                }, pending.request)
            } catch (_: Exception) {
                val pending = work
                if (pending == null) {
                    if (!synchronized(lock) { disposed }) reply.error("file_export", "Cannot choose destination", null)
                } else finish(pending, false, "Cannot choose destination")
            }
        }
    }

    fun dispose() {
        val previous = synchronized(lock) {
            if (disposed) return
            disposed = true
            activity.clear()
            val pending = listOfNotNull(picker, operation)
            for (work in pending) work.reply = null
            picker = null
            operation = null
            pending
        }
        try { channel.setMethodCallHandler(null) } finally {
            try {
                for (work in previous) {
                    work.io.cancel(dispose = true)
                    discardDestination(work)
                }
            } finally { executor.shutdownNow() }
        }
    }

    fun onResult(code: Int, result: Int, data: Intent?): Boolean {
        val work = synchronized(lock) {
            val pending = picker
            if (disposed || pending == null || pending.request != code) return false
            picker = null
            operation = pending
            pending
        }
        val uri = data?.data
        if (result != Activity.RESULT_OK || uri == null) {
            work.io.succeed()
            finish(work, false)
            return true
        }
        val live = synchronized(lock) {
            // This URI belongs only to this ACTION_CREATE_DOCUMENT request.
            work.destination = uri
            !disposed && operation === work
        }
        if (!live) {
            discardDestination(work)
            return true
        }
        try {
            executor.execute {
                try {
                    work.io.check()
                    val signal = work.io.signal()
                    try {
                        work.io.check()
                        val descriptor = resolver.openAssetFileDescriptor(uri, "wt", signal) ?: error("Cannot open destination")
                        tracked(work, descriptor) { asset ->
                            tracked(work, asset.createOutputStream()) { output ->
                                tracked(work, work.source.inputStream()) { input ->
                                    val buffer = ByteArray(65536)
                                    while (true) {
                                        work.io.check()
                                        val count = input.read(buffer)
                                        if (count < 0) break
                                        if (count == 0) { Thread.sleep(2); continue }
                                        work.io.check()
                                        output.write(buffer, 0, count)
                                    }
                                }
                                work.io.check()
                                output.flush()
                                work.io.check()
                            }
                        }
                    } finally { work.io.release(signal) }
                    work.io.check()
                    check(work.io.succeed()) { "Export cancelled" }
                    finish(work, true)
                } catch (_: Exception) {
                    discardDestination(work)
                    finish(work, false, "File copy failed")
                }
            }
        } catch (_: Exception) {
            discardDestination(work)
            finish(work, false, "File copy unavailable")
        }
        return true
    }

    private fun discardDestination(work: Export) {
        if (!work.io.cancel()) return
        val uri = work.destination ?: return
        if (!work.deletionScheduled.compareAndSet(false, true)) return
        val currentResolver = resolver
        Thread({
            try { currentResolver.delete(uri, null, null) } catch (_: Exception) {}
        }, "bandu-export-discard").apply { isDaemon = true }.start()
    }

    private fun finish(work: Export, value: Boolean, error: String? = null) {
        main.post {
            val reply = synchronized(lock) {
                if (disposed || (picker !== work && operation !== work)) null else {
                    if (picker === work) picker = null
                    if (operation === work) operation = null
                    work.reply.also { work.reply = null }
                }
            }
            if (reply != null) {
                if (error == null && work.io.succeeded()) reply.success(value)
                else reply.error("file_export", error ?: "File copy cancelled", null)
            }
        }
    }

    private fun <T : Closeable, R> tracked(work: Export, resource: T, operation: (T) -> R): R {
        work.io.track(resource)
        try { return resource.use { work.io.check(); operation(it) } } finally { work.io.release(resource) }
    }
}
