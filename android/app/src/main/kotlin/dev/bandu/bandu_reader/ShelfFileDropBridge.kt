package dev.bandu.bandu_reader

import android.app.Activity
import android.content.ClipDescription
import android.graphics.RectF
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.view.DragAndDropPermissions
import android.view.DragEvent
import android.view.View
import android.view.ViewGroup
import io.flutter.embedding.android.FlutterView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.Closeable
import java.io.File
import java.lang.ref.WeakReference
import java.nio.file.Files
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/** External URI drops are copied with bounded memory, with grants held until
 * Dart's awaited import completes. Never requests broad storage permission. */
class ShelfFileDropBridge(owner: Activity, messenger: BinaryMessenger) {
    private val activity = WeakReference(owner)
    private val resolver = owner.applicationContext.contentResolver
    private val cacheRoot = File(owner.cacheDir, "shelf-drops")
    private val channel = MethodChannel(messenger, "dev.bandu/shelf-file-drop")
    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private val bounds = RectF()
    private var target: View? = null
    private var enabled = false
    private var hover = false
    @Volatile private var disposed = false
    @Volatile private var operation: Transfer? = null
    private val extensions = setOf("txt", "md", "epub", "pdf", "zip", "cbz")

    private class Transfer(val permission: DragAndDropPermissions?) {
        val io = SafIoOperation()
        val cleaned = AtomicBoolean()
        var directory: File? = null
    }

    private val attach = Runnable {
        if (!disposed) {
            target = activity.get()?.window?.decorView?.let { findFlutterView(it) }
            target?.setOnDragListener { _, event -> onDrag(event) }
        }
    }

    init {
        channel.setMethodCallHandler { call, reply ->
            if (call.method != "setTarget") { reply.notImplemented(); return@setMethodCallHandler }
            val data = call.arguments as? Map<*, *>
            enabled = !disposed && data?.get("enabled") == true
            if (enabled) {
                val coordinates = listOf("left", "top", "right", "bottom")
                    .map { (data?.get(it) as? Number)?.toFloat() }
                if (coordinates.any { it == null || !it.isFinite() }) enabled = false
                else {
                    bounds.set(coordinates[0]!!, coordinates[1]!!, coordinates[2]!!, coordinates[3]!!)
                    if (bounds.isEmpty) enabled = false
                }
            }
            if (!enabled) setHover(false)
            reply.success(!disposed)
        }
        owner.window.decorView.post(attach)
    }

    private fun findFlutterView(view: View): FlutterView? {
        if (view is FlutterView) return view
        if (view is ViewGroup) for (i in 0 until view.childCount) {
            findFlutterView(view.getChildAt(i))?.let { return it }
        }
        return null
    }

    private fun acceptsDescription(description: ClipDescription?): Boolean {
        if (description == null) return false
        return (0 until description.mimeTypeCount).any {
            val mime = description.getMimeType(it)
            mime == "text/uri-list" || mime == "text/plain" || mime == "text/markdown" ||
                mime == "application/epub+zip" || mime == "application/pdf" ||
                mime == "application/zip" || mime == "application/x-zip-compressed" ||
                mime == "application/x-cbz" || mime == "application/vnd.comicbook+zip" ||
                mime == "application/octet-stream"
        }
    }

    private fun onDrag(event: DragEvent): Boolean {
        if (disposed || event.localState != null) return false
        return when (event.action) {
            DragEvent.ACTION_DRAG_STARTED -> enabled && operation == null && acceptsDescription(event.clipDescription)
            DragEvent.ACTION_DRAG_ENTERED, DragEvent.ACTION_DRAG_LOCATION -> {
                setHover(enabled && operation == null && bounds.contains(event.x, event.y))
                true
            }
            DragEvent.ACTION_DRAG_EXITED, DragEvent.ACTION_DRAG_ENDED -> { setHover(false); true }
            DragEvent.ACTION_DROP -> {
                setHover(false)
                if (!enabled || operation != null || !bounds.contains(event.x, event.y)) false
                else receive(event)
            }
            else -> false
        }
    }

    private fun setHover(value: Boolean) {
        if (hover == value || disposed) return
        hover = value
        channel.invokeMethod("hover", value)
    }

    private fun receive(event: DragEvent): Boolean {
        val owner = activity.get() ?: return false
        val clip = event.clipData ?: return false
        val uris = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
            .filter { it.scheme == "content" || it.scheme == "file" }.distinct()
        if (uris.isEmpty()) return false // Plain text/URLs never become imports.
        val permission = try { owner.requestDragAndDropPermissions(event) } catch (_: Exception) { null }
        val transfer = Transfer(permission)
        operation = transfer
        channel.invokeMethod("preparing", true)
        try {
            executor.execute {
                try {
                    transfer.io.check()
                    check(cacheRoot.isDirectory || cacheRoot.mkdirs())
                    val directory = Files.createTempDirectory(cacheRoot.toPath(), "drop-").toFile()
                    transfer.directory = directory
                    val paths = ArrayList<String>()
                    uris.forEachIndexed { index, uri ->
                        transfer.io.check()
                        val name = sourceName(transfer, uri)
                        if (name.substringAfterLast('.', "").lowercase(Locale.ROOT) !in extensions) return@forEachIndexed
                        val folder = File(directory, index.toString()).apply { check(mkdir()) }
                        val destination = File(folder, name)
                        val signal = transfer.io.signal()
                        try {
                            val asset = resolver.openAssetFileDescriptor(uri, "r", signal) ?: error("No source stream")
                            tracked(transfer, asset) { descriptor ->
                                tracked(transfer, descriptor.createInputStream()) { input ->
                                    tracked(transfer, destination.outputStream()) { output ->
                                        val buffer = ByteArray(65536)
                                        while (true) {
                                            transfer.io.check()
                                            val count = input.read(buffer)
                                            if (count < 0) break
                                            if (count == 0) { Thread.sleep(2); continue }
                                            transfer.io.check()
                                            output.write(buffer, 0, count)
                                        }
                                    }
                                }
                            }
                        } finally { transfer.io.release(signal) }
                        paths.add(destination.absolutePath)
                    }
                    transfer.io.check()
                    main.post {
                        if (disposed || operation !== transfer) { clean(transfer); return@post }
                        // A method result is delivered only after Dart awaited onPaths.
                        channel.invokeMethod("drop", paths, object : MethodChannel.Result {
                            override fun success(result: Any?) = finish(transfer)
                            override fun error(code: String, message: String?, details: Any?) = finish(transfer)
                            override fun notImplemented() = finish(transfer)
                        })
                    }
                } catch (_: Exception) {
                    main.post {
                        if (!disposed && operation === transfer) channel.invokeMethod("error", null)
                        finish(transfer)
                    }
                }
            }
        } catch (_: Exception) {
            channel.invokeMethod("error", null)
            finish(transfer)
        }
        return true
    }

    private fun sourceName(transfer: Transfer, uri: Uri): String {
        val signal = transfer.io.signal()
        val display = try {
            if (uri.scheme == "file") uri.path?.let { File(it).name }
            else resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null, signal)?.let { cursor ->
                tracked(transfer, cursor) { if (it.moveToFirst()) it.getString(0) else null }
            }
        } finally { transfer.io.release(signal) }
        val name = (display ?: uri.lastPathSegment ?: "")
            .replace(Regex("[\\\\/\\x00-\\x1f:*?\"<>|]"), "_")
        check(name.isNotEmpty() && name != "." && name != "..")
        return name
    }

    private fun <T : Closeable, R> tracked(transfer: Transfer, resource: T, action: (T) -> R): R {
        transfer.io.track(resource)
        try { return resource.use(action) } finally { transfer.io.release(resource) }
    }

    private fun finish(transfer: Transfer) {
        if (operation === transfer) operation = null
        try { executor.execute { clean(transfer) } }
        catch (_: Exception) { Thread({ clean(transfer) }, "bandu-drop-cleanup").start() }
    }

    private fun clean(transfer: Transfer) {
        if (!transfer.cleaned.compareAndSet(false, true)) return
        try { transfer.permission?.release() } catch (_: Exception) {}
        val directory = transfer.directory ?: return
        // Only this transfer's newly-created, app-private directory is removed.
        try {
            if (directory.parentFile?.canonicalFile == cacheRoot.canonicalFile && directory.name.startsWith("drop-")) {
                directory.deleteRecursively()
            }
        } catch (_: Exception) {}
    }

    fun dispose() {
        if (disposed) return
        disposed = true
        enabled = false
        activity.get()?.window?.decorView?.removeCallbacks(attach)
        target?.setOnDragListener(null)
        target = null
        channel.setMethodCallHandler(null)
        val transfer = operation
        operation = null
        if (transfer != null) {
            transfer.io.cancel(dispose = true)
            // Queue cleanup after the copy worker exits; never remove its output mid-write.
            try { executor.execute { clean(transfer) } } catch (_: Exception) {}
        }
        executor.shutdown()
        activity.clear()
    }
}
