package dev.bandu.bandu_reader

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract as Docs
import com.mr.flutter.plugin.filepicker.FilePickerDelegate
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.Closeable
import java.io.File
import java.lang.ref.WeakReference
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

// Shared by both native pickers. Never reuse a retired request in this process.
private val safRequestCodes = AtomicInteger(0xBA10)
private fun reservedSafRequestCode(code: Int): Boolean =
    code == FilePickerDelegate.REQUEST_CODE || code == FilePickerDelegate.SAVE_FILE_CODE

internal fun nextSafRequestCode(): Int {
    while (true) {
        val current = safRequestCodes.get()
        check(current <= 0xFFFF) { "Document request codes exhausted; reopen the app" }
        if (safRequestCodes.compareAndSet(current, current + 1) && !reservedSafRequestCode(current)) return current
    }
}

// Retired requests must not reach another plugin's unknown-result handler.
internal fun ownsSafRequestCode(code: Int): Boolean =
    code >= 0xBA10 && code < safRequestCodes.get() && !reservedSafRequestCode(code)

/** Resources belong to one operation, independently of its Activity or channel. */
internal class SafIoOperation {
    private val lock = Any()
    private var cancelled = false
    private var disposed = false
    private var successful = false
    private val signals = HashSet<CancellationSignal>()
    private val resources = HashSet<Closeable>()

    fun check() {
        synchronized(lock) { kotlin.check(!cancelled && !disposed) { "Operation cancelled" } }
    }

    fun isCancelled(): Boolean = synchronized(lock) { cancelled || disposed }
    fun succeeded(): Boolean = synchronized(lock) { successful }
    fun canNotify(): Boolean = synchronized(lock) { !disposed && !cancelled }

    fun signal(): CancellationSignal {
        val signal = CancellationSignal()
        val accepted = synchronized(lock) {
            if (cancelled || disposed || successful) false else { signals.add(signal); true }
        }
        if (!accepted) {
            try { signal.cancel() } catch (_: Exception) {}
            error("Operation cancelled")
        }
        return signal
    }

    fun release(signal: CancellationSignal) { synchronized(lock) { signals.remove(signal) } }

    fun <T : Closeable> track(resource: T): T {
        val accepted = synchronized(lock) {
            if (cancelled || disposed || successful) false else { resources.add(resource); true }
        }
        if (!accepted) {
            try { resource.close() } catch (_: Exception) {}
            error("Operation cancelled")
        }
        return resource
    }

    fun release(resource: Closeable) { synchronized(lock) { resources.remove(resource) } }

    fun succeed(): Boolean = synchronized(lock) {
        if (cancelled || disposed) false else { successful = true; true }
    }

    // True means cancellation won before success. Never close/delete a success.
    fun cancel(dispose: Boolean = false): Boolean {
        var pendingSignals: List<CancellationSignal> = emptyList()
        var pendingResources: List<Closeable> = emptyList()
        val cancelledBeforeSuccess = synchronized(lock) {
            if (dispose) disposed = true
            if (successful) false else {
                if (!cancelled) {
                    cancelled = true
                    pendingSignals = signals.toList()
                    pendingResources = resources.toList()
                }
                true
            }
        }
        // Each provider cancellation/close may itself block. Start each once,
        // independently, instead of queuing behind the blocked worker or making
        // one blocking close prevent the remaining resources from closing.
        for (signal in pendingSignals) {
            Thread({ try { signal.cancel() } catch (_: Exception) {} },
                "bandu-saf-cancel").apply { isDaemon = true }.start()
        }
        for (resource in pendingResources) {
            Thread({ try { resource.close() } catch (_: Exception) {} },
                "bandu-saf-close").apply { isDaemon = true }.start()
        }
        return cancelledBeforeSuccess
    }
}

/** SAF access stays read-only. Only a freshly reserved app-private output is written. */
class ComicFolderBridge(owner: Activity, messenger: BinaryMessenger) {
    private val activity = WeakReference(owner)
    private val resolver = owner.applicationContext.contentResolver
    private val privateRoot = File(owner.applicationInfo.dataDir).canonicalPath + File.separator
    private val channel = MethodChannel(messenger, "dev.bandu/comic_folder")
    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val lock = Any()
    private var disposed = false
    private var picker: Pick? = null
    private var selected: Uri? = null
    private var job: Work? = null
    private class Pick(val request: Int, var reply: MethodChannel.Result?)
    private class Work(val token: String?, var reply: MethodChannel.Result?, val output: File? = null) {
        val io = SafIoOperation()
    }
    private data class Page(val uri: Uri, val name: String, val bytes: Long)

    init {
        channel.setMethodCallHandler { call, reply ->
            if (synchronized(lock) { disposed }) return@setMethodCallHandler
            when (call.method) {
                "pick" -> {
                    val waiting = try {
                        synchronized(lock) {
                            if (picker != null || job != null) null else {
                                Pick(nextSafRequestCode(), reply).also { picker = it }
                            }
                        }
                    } catch (_: Exception) {
                        reply.error("folder", "Cannot choose folder", null)
                        return@setMethodCallHandler
                    }
                    if (waiting == null) reply.error("busy", "A folder operation is pending", null)
                    else try {
                        val current = activity.get() ?: error("Activity detached")
                        current.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }, waiting.request)
                    } catch (_: Exception) {
                        val result = synchronized(lock) {
                            if (disposed || picker !== waiting) null else {
                                picker = null
                                waiting.reply.also { waiting.reply = null }
                            }
                        }
                        result?.error("folder", "Cannot choose folder", null)
                    }
                }
                "cancel" -> {
                    val token = call.argument<String>("job")
                    val current = synchronized(lock) { job?.takeIf { token != null && it.token == token } }
                    current?.io?.cancel()
                    reply.success(null)
                }
                "pack" -> {
                    if (synchronized(lock) { job != null || picker != null }) {
                        reply.error("busy", "A folder operation is pending", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val uri = Uri.parse(call.argument<String>("uri") ?: error("Missing tree"))
                        require(synchronized(lock) { uri == selected } && Docs.isTreeUri(uri))
                        val file = File(call.argument<String>("path") ?: error("Missing output")).canonicalFile
                        require(file.path.startsWith(privateRoot) && file.name.matches(Regex("[0-9]+-[0-9a-f]+\\.cbz\\.partial")) && file.isFile && file.length() == 0L)
                        val token = call.argument<String>("job") ?: error("Missing job")
                        val work = Work(token, reply, file)
                        synchronized(lock) { check(!disposed && job == null && picker == null); job = work }
                        submit(work) {
                            var failure: String? = null
                            try {
                                pack(uri, file, work)
                                check(work.io.succeed()) { "Import paused" }
                            } catch (_: Exception) {
                                failure = if (work.io.isCancelled()) "Import paused" else "Cannot read image folder"
                            } finally {
                                if (!work.io.succeeded()) try { file.delete() } catch (_: Exception) {}
                            }
                            finish(work, failure)
                        }
                    } catch (_: Exception) { reply.error("folder", "Invalid folder or output", null) }
                }
                else -> reply.notImplemented()
            }
        }
    }

    fun dispose() {
        val previous = synchronized(lock) {
            if (disposed) return
            disposed = true
            activity.clear()
            picker?.reply = null
            picker = null
            selected = null
            job?.also { it.reply = null; job = null }
        }
        try { channel.setMethodCallHandler(null) } finally {
            try {
                previous?.io?.cancel(dispose = true)
                previous?.let { discardPartial(it) }
            } finally { executor.shutdownNow() }
        }
    }

    fun onResult(code: Int, result: Int, data: Intent?): Boolean {
        val work = synchronized(lock) {
            val waiting = picker
            if (disposed || waiting == null || waiting.request != code) return false
            picker = null
            Work(null, waiting.reply).also { waiting.reply = null; job = it }
        }
        val uri = data?.data
        if (result != Activity.RESULT_OK || uri == null) {
            work.io.succeed()
            finish(work, null)
            return true
        }
        try {
            require(Docs.isTreeUri(uri))
            val root = Docs.buildDocumentUriUsingTree(uri, Docs.getTreeDocumentId(uri))
            submit(work) {
                try {
                    // The display-name lookup is a provider operation too.
                    val name = try {
                        withSignal(work) { signal ->
                            val cursor = resolver.query(root, arrayOf(Docs.Document.COLUMN_DISPLAY_NAME), null, null, null, signal)
                            if (cursor == null) null else tracked(work, cursor) { if (it.moveToFirst()) it.getString(0) else null }
                        }
                    } catch (_: Exception) { work.io.check(); null }
                    work.io.check()
                    check(work.io.succeed()) { "Import paused" }
                    finish(work, null, uri, mapOf("uri" to uri.toString(), "name" to (name ?: "图片文件夹")))
                } catch (_: Exception) { finish(work, "Cannot read selected folder") }
            }
        } catch (_: Exception) { finish(work, "Cannot read selected folder") }
        return true
    }

    private fun discardPartial(work: Work) {
        val file = work.output ?: return
        if (!work.io.cancel()) return
        Thread({ try { file.delete() } catch (_: Exception) {} }, "bandu-saf-partial").apply { isDaemon = true }.start()
    }

    private fun submit(work: Work, operation: () -> Unit) {
        try { executor.execute { operation() } } catch (_: Exception) {
            work.io.cancel()
            discardPartial(work)
            finish(work, "Folder operation unavailable")
        }
    }

    private fun finish(work: Work, error: String?, selection: Uri? = null, value: Any? = null) {
        main.post {
            val reply = synchronized(lock) {
                if (disposed || job !== work) null else {
                    job = null
                    selected = if (error == null && work.io.succeeded()) selection else null
                    work.reply.also { work.reply = null }
                }
            }
            if (reply != null) {
                if (error == null && work.io.succeeded()) reply.success(value)
                else reply.error("folder", error ?: "Import paused", null)
            }
        }
    }

    private fun <T> withSignal(work: Work, operation: (CancellationSignal) -> T): T {
        val signal = work.io.signal()
        try { work.io.check(); return operation(signal) } finally { work.io.release(signal) }
    }

    private fun <T : Closeable, R> tracked(work: Work, resource: T, operation: (T) -> R): R {
        work.io.track(resource)
        try { return resource.use { work.io.check(); operation(it) } } finally { work.io.release(resource) }
    }

    private fun pack(tree: Uri, target: File, work: Work) {
        val stack = ArrayDeque<Pair<String, String>>()
        stack.add(Docs.getTreeDocumentId(tree) to "")
        val seen = HashSet<String>()
        val names = HashSet<String>()
        val pages = ArrayList<Page>()
        var nodes = 0
        var total = 0L
        var copied = 0
        var bytes = 0L
        var last = 0L
        fun report(scanning: Boolean, force: Boolean = false) {
            work.io.check()
            val now = System.nanoTime()
            if (!force && now - last < 100_000_000L) return
            last = now
            val values = mapOf("job" to work.token, "files" to if (scanning) pages.size else copied,
                "totalFiles" to pages.size, "bytes" to bytes, "totalBytes" to total, "scanning" to scanning)
            main.post {
                if (synchronized(lock) { !disposed && job === work } && work.io.canNotify()) {
                    channel.invokeMethod("progress", values)
                }
            }
        }
        while (stack.isNotEmpty()) {
            work.io.check()
            val (id, prefix) = stack.removeLast()
            require(seen.add(id)) { "Cyclic directory" }
            val uri = Docs.buildChildDocumentsUriUsingTree(tree, id)
            withSignal(work) { signal ->
                val cursor = resolver.query(uri, arrayOf(Docs.Document.COLUMN_DOCUMENT_ID, Docs.Document.COLUMN_DISPLAY_NAME,
                    Docs.Document.COLUMN_MIME_TYPE, Docs.Document.COLUMN_SIZE), null, null, null, signal) ?: error("Cannot list directory")
                tracked(work, cursor) {
                    while (it.moveToNext()) {
                        work.io.check(); require(++nodes <= 100000)
                        val child = it.getString(0); val name = it.getString(1) ?: continue
                        require(name.isNotEmpty() && name.length <= 4096 && !name.any { ch -> ch == '/' || ch == '\\' || ch == ':' || ch < ' ' } && name != "." && name != "..")
                        if (name.startsWith(".") || name == "__MACOSX") continue
                        val relative = prefix + name
                        require(relative.length <= 4096 && names.add(relative))
                        if (it.getString(2) == Docs.Document.MIME_TYPE_DIR) stack.add(child to "$relative/")
                        else if (name.substringAfterLast('.', "").lowercase() in setOf("jpg", "jpeg", "png", "webp", "gif", "bmp")) {
                            val size = if (it.isNull(3)) 0L else it.getLong(3).coerceAtLeast(0)
                            pages.add(Page(Docs.buildDocumentUriUsingTree(tree, child), relative, size)); total += size
                        }
                        report(true)
                    }
                }
            }
        }
        require(pages.isNotEmpty()) { "No images" }
        // Provider cursor order and import time must not change a snapshot's identity.
        pages.sortBy { it.name }
        report(false, true)
        tracked(work, ZipOutputStream(target.outputStream().buffered(65536))) { zip ->
            zip.setLevel(0)
            val buffer = ByteArray(65536)
            for (page in pages) {
                work.io.check()
                zip.putNextEntry(ZipEntry(page.name).apply { time = 315532800000L })
                var pageBytes = 0L
                withSignal(work) { signal ->
                    val descriptor = resolver.openAssetFileDescriptor(page.uri, "r", signal) ?: error("Cannot open image")
                    tracked(work, descriptor) { asset ->
                        tracked(work, asset.createInputStream()) { input ->
                            while (true) {
                                work.io.check()
                                val n = input.read(buffer)
                                if (n < 0) break
                                if (n == 0) { Thread.sleep(2); continue }
                                work.io.check(); zip.write(buffer, 0, n); pageBytes += n; bytes += n; report(false)
                            }
                        }
                    }
                }
                require(page.bytes == 0L || pageBytes == page.bytes) { "Image changed while importing" }
                zip.closeEntry(); copied++; report(false)
            }
        }
        work.io.check(); report(false, true)
    }
}
