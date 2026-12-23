package work.jacobmoura.remotepi

import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val pickerRequest = 0x5250
    private var pendingPicker: MethodChannel.Result? = null
    private val io = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "remote_pi/files")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pick" -> pick(result)
                    "read" -> runIo(result) {
                        val uri = Uri.parse(requireNotNull(call.argument<String>("uri")))
                        val limit = requireNotNull(call.argument<Int>("maxBytes"))
                        require(uri.scheme == ContentResolver.SCHEME_CONTENT)
                        require(limit in 0..(2 * 1024 * 1024))
                        // Never trust a provider's SIZE. Probe one byte past the
                        // approved limit, including for unknown-size documents.
                        val bytes = requireNotNull(contentResolver.openInputStream(uri)).use {
                            it.readNBytes(limit + 1)
                        }
                        if (bytes.size > limit) throw TooLarge()
                        bytes
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun pick(result: MethodChannel.Result) {
        if (pendingPicker != null) {
            result.error("busy", "Picker already open", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
        pendingPicker = result
        try {
            startActivityForResult(intent, pickerRequest)
        } catch (e: Exception) {
            pendingPicker = null
            result.error("pick_failed", e.message, null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != pickerRequest) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val result = pendingPicker ?: return
        pendingPicker = null
        if (resultCode != RESULT_OK || data == null) {
            result.success(emptyList<Any>())
            return
        }
        val clip = data.clipData
        val uris = if (clip == null) {
            listOfNotNull(data.data)
        } else {
            (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
        }
        runIo(result) {
            uris.map { uri ->
                try {
                    metadata(uri)
                } catch (_: Exception) {
                    // Null item = failed query. Dart keeps the other selections.
                    null
                }
            }
        }
    }

    private fun metadata(uri: Uri): Map<String, Any?> {
        require(uri.scheme == ContentResolver.SCHEME_CONTENT)
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val cursor = contentResolver.query(uri, columns, null, null, null)
        return requireNotNull(cursor).use {
            check(it.moveToFirst())
            val name = it.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            val size = it.getColumnIndex(OpenableColumns.SIZE)
            mapOf(
                "uri" to uri.toString(),
                // Null name = use the decoded URI basename in Dart.
                "name" to if (name < 0 || it.isNull(name)) null else it.getString(name),
                "mime" to contentResolver.getType(uri),
                "size" to if (size < 0 || it.isNull(size)) null else it.getLong(size),
            )
        }
    }

    private class TooLarge : Exception()

    private fun runIo(result: MethodChannel.Result, block: () -> Any) {
        io.execute {
            try {
                val value = block()
                runOnUiThread { result.success(value) }
            } catch (_: TooLarge) {
                runOnUiThread { result.error("too_large", "File exceeds budget", null) }
            } catch (e: Exception) {
                runOnUiThread { result.error("read_failed", e.message, null) }
            }
        }
    }

    override fun onDestroy() {
        io.shutdown()
        super.onDestroy()
    }
}
