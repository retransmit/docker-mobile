package dev.retransmit.docker_mobile

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.view.WindowManager
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.Executors

/** What the app needs from Android and no package gives in the way it is needed. */
class PhoneChannel(private val activity: Activity, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "docker_mobile/phone")
    private val main = Handler(Looper.getMainLooper())

    /** Files are read and written here, one step after the other, never on the thread of the screen. */
    private val files = Executors.newSingleThreadExecutor()
    private var dialog: MethodChannel.Result? = null

    private class Reading(val stream: InputStream, val copy: File?)
    private class Writing(val stream: OutputStream, val uri: Uri)

    private val reading = HashMap<Int, Reading>()
    private val writing = HashMap<Int, Writing>()
    private var lastId = 0

    init {
        channel.setMethodCallHandler(this)
        // Left by an app that was ended in the middle.
        files.execute {
            activity.cacheDir.listFiles { f -> f.name.startsWith(COPY) }?.forEach { it.delete() }
        }
    }

    fun close() {
        channel.setMethodCallHandler(null)
        files.execute {
            reading.values.forEach { closeQuietly(it) }
            // Whatever was being written is not whole.
            writing.values.forEach { discard(it) }
            reading.clear()
            writing.clear()
        }
        files.shutdown()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hideInRecents" -> result.success(hideInRecents(call.arguments as Boolean))
            "saveAs" -> openDialog(
                Intent(Intent.ACTION_CREATE_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE)
                    .setType(typeOf(call.arguments as String))
                    .putExtra(Intent.EXTRA_TITLE, call.arguments as String),
                SAVE, result,
            )
            "openFiles" -> openDialog(
                Intent(Intent.ACTION_OPEN_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("*/*")
                    .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true),
                OPEN, result,
            )
            "startWriting" -> work(result) { startWriting(Uri.parse(call.arguments as String)) }
            "write" -> work(result) {
                writing.getValue(call.argument<Int>("id")!!).stream.write(call.argument<ByteArray>("bytes")!!)
                null
            }
            "endWriting" -> work(result) {
                val w = writing.remove(call.argument<Int>("id")!!)!!
                if (call.argument<Boolean>("whole")!!) {
                    try {
                        w.stream.flush()
                        w.stream.close()
                    } catch (e: Exception) {
                        discard(w)
                        throw e
                    }
                } else {
                    discard(w)
                }
                null
            }
            "deleteIfEmpty" -> work(result) {
                val uri = Uri.parse(call.arguments as String)
                if (sizeOf(uri) == 0L) delete(uri)
                null
            }
            "startReading" -> work(result) { startReading(Uri.parse(call.arguments as String)) }
            "read" -> work(result) { read(reading.getValue(call.arguments as Int).stream) }
            "endReading" -> work(result) { reading.remove(call.arguments as Int)?.let { closeQuietly(it) }; null }
            else -> result.notImplemented()
        }
    }

    private fun work(result: MethodChannel.Result, step: () -> Any?) {
        if (files.isShutdown) return result.error("closed", "The app is closing", null)
        files.execute {
            try {
                val answer = step()
                main.post { result.success(answer) }
            } catch (e: Exception) {
                val full = generateSequence<Throwable>(e) { it.cause }.any { it.message?.contains("ENOSPC") == true }
                main.post { result.error(if (full) "full" else "failed", e.javaClass.simpleName, null) }
            }
        }
    }

    // The dialogs of the phone.

    private fun openDialog(intent: Intent, code: Int, result: MethodChannel.Result) {
        if (dialog != null) return result.error("busy", "A dialog is open", null)
        dialog = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, code)
        } catch (e: ActivityNotFoundException) {
            dialog = null
            result.error("missing", "This phone has no app for files", null)
        }
    }

    fun onActivityResult(code: Int, answer: Int, data: Intent?): Boolean {
        if (code != SAVE && code != OPEN) return false
        val result = dialog ?: return true
        dialog = null
        val ok = answer == Activity.RESULT_OK && data != null
        if (code == SAVE) {
            result.success(if (ok) data?.data?.toString() else null)
            return true
        }
        val chosen = ArrayList<Uri>()
        if (ok) {
            val several = data?.clipData
            if (several != null) for (i in 0 until several.itemCount) chosen.add(several.getItemAt(i).uri)
            else data?.data?.let { chosen.add(it) }
        }
        work(result) { chosen.map { mapOf("uri" to it.toString(), "name" to nameOf(it)) } }
        return true
    }

    /** With the wrong type Android puts a number behind the ending of a name that is taken. */
    private fun typeOf(name: String): String =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            ?: "application/octet-stream"

    private fun nameOf(uri: Uri): String {
        activity.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0)?.let { name -> return name }
        }
        return uri.lastPathSegment ?: ""
    }

    // Writing.

    private fun startWriting(uri: Uri): Int {
        val stream = openEmptied(uri)
        writing[++lastId] = Writing(stream, uri)
        return lastId
    }

    /** For writing, with nothing left of what was in it: "w" alone keeps the end of a longer file. */
    private fun openEmptied(uri: Uri): OutputStream {
        try {
            activity.contentResolver.openOutputStream(uri, "wt")?.let { return it }
        } catch (_: Exception) {
            // Not every place knows that way.
        }
        val file = activity.contentResolver.openFileDescriptor(uri, "rw") ?: throw IllegalStateException()
        val stream = ParcelFileDescriptor.AutoCloseOutputStream(file)
        try {
            stream.channel.truncate(0)
        } catch (e: Exception) {
            stream.close()
            throw e
        }
        return stream
    }

    private fun sizeOf(uri: Uri): Long = activity.contentResolver.openAssetFileDescriptor(uri, "r")?.use { it.length } ?: -1

    private fun discard(w: Writing) {
        try {
            w.stream.close()
        } catch (_: Exception) {
        }
        delete(w.uri)
    }

    private fun delete(uri: Uri) {
        try {
            DocumentsContract.deleteDocument(activity.contentResolver, uri)
        } catch (_: Exception) {
            // Some places cannot delete. Then at least nothing is in it.
            try {
                activity.contentResolver.openOutputStream(uri, "wt")?.close()
            } catch (_: Exception) {
            }
        }
    }

    // Reading.

    /** An archive says the size of a file first, and not every place knows it: then the file is copied here before. */
    private fun startReading(uri: Uri): Map<String, Any> {
        val size = sizeOf(uri)
        val stream = activity.contentResolver.openInputStream(uri) ?: throw IllegalStateException()
        val id = ++lastId
        if (size >= 0) {
            reading[id] = Reading(stream, null)
            return mapOf("id" to id, "size" to size)
        }
        val copy = File.createTempFile(COPY, null, activity.cacheDir)
        try {
            stream.use { from -> copy.outputStream().use { from.copyTo(it) } }
        } catch (e: Exception) {
            copy.delete()
            throw e
        }
        reading[id] = Reading(copy.inputStream(), copy)
        return mapOf("id" to id, "size" to copy.length())
    }

    /** The next piece; empty at the end. */
    private fun read(stream: InputStream): ByteArray {
        val piece = ByteArray(256 * 1024)
        val n = stream.read(piece)
        return if (n <= 0) ByteArray(0) else piece.copyOf(n)
    }

    private fun closeQuietly(r: Reading) {
        try {
            r.stream.close()
        } catch (_: Exception) {
        }
        r.copy?.delete()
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

    private companion object {
        const val COPY = "upload"
        const val SAVE = 4101
        const val OPEN = 4102
    }
}
