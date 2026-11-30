package dev.localchat.mobile_llm_app

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.StatFs
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    private val worker = Executors.newSingleThreadExecutor()
    private val cancelled = AtomicBoolean(false)
    private lateinit var files: MethodChannel
    private lateinit var speech: SpeechBridge
    private lateinit var vault: ProprietaryVault
    private class InvalidArtifact : Exception()
    private var picking: MethodChannel.Result? = null

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        val messenger = engine.dartExecutor.binaryMessenger
        speech = SpeechBridge(this).also { it.register(messenger) }
        vault = ProprietaryVault(this).also { it.register(messenger) }
        files = MethodChannel(messenger, "pocket/files")
        files.setMethodCallHandler { call, result ->
            when (call.method) {
                "space" -> result.success(StatFs(filesDir.path).availableBytes)
                "pick" -> {
                    if (picking != null) { result.error("busy", "Picker already open", null); return@setMethodCallHandler }
                    picking = result
                    try {
                        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            type = "*/*"
                            addCategory(Intent.CATEGORY_OPENABLE)
                        }, 792)
                    } catch (e: Exception) {
                        picking = null
                        result.error("importFailed", e.message, null)
                    }
                }
                "cancel" -> { cancelled.set(true); result.success(null) }
                "copy", "copyAdapter" -> {
                    val isAdapter = call.method == "copyAdapter"
                    val uri = Uri.parse(call.argument<String>("uri"))
                    val dest = File(call.argument<String>("destination")!!)
                    val sha = if (isAdapter) null else requireNotNull(call.argument<String>("sha"))
                    val size = call.argument<Number>("bytes")!!.toLong()
                    val alternateSize = call.argument<Number>("alternateBytes")?.toLong()
                    val alternateSha = call.argument<String>("alternateSha")
                    val maximumSize = maxOf(size, alternateSize ?: size)
                    cancelled.set(false)
                    worker.execute {
                        try {
                            val digest = MessageDigest.getInstance("SHA-256")
                            var total = 0L
                            var last = 0L
                            requireNotNull(contentResolver.openInputStream(uri)).use { input ->
                                dest.outputStream().buffered().use { output ->
                                    val buffer = ByteArray(1024 * 1024)
                                    while (true) {
                                        check(!cancelled.get()) { "Import cancelled" }
                                        val n = input.read(buffer)
                                        if (n < 0) break
                                        total += n
                                        if (total > maximumSize) throw InvalidArtifact()
                                        output.write(buffer, 0, n)
                                        digest.update(buffer, 0, n)
                                        if (total - last >= 16L * 1024 * 1024) {
                                            last = total
                                            val copied = total
                                            runOnUiThread { files.invokeMethod("progress", copied) }
                                        }
                                    }
                                }
                            }
                            val actual = digest.digest().joinToString("") { "%02x".format(it) }
                            val primary = total == size && actual == sha
                            val alternate = total == alternateSize && actual == alternateSha
                            if (!isAdapter && !primary && !alternate) throw InvalidArtifact()
                            runOnUiThread { result.success(if (isAdapter) actual else null) }
                        } catch (e: Exception) {
                            dest.delete()
                            val code = when {
                                e !is InvalidArtifact -> "importFailed"
                                isAdapter -> "invalidLoraAdapter"
                                else -> "invalidWeightFile"
                            }
                            runOnUiThread { result.error(code, null, null) }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    @Deprecated("Flutter activity result bridge")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 792) {
            picking?.success(if (resultCode == Activity.RESULT_OK) data?.data?.toString() else null)
            picking = null
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (::speech.isInitialized && speech.onRequestPermissionsResult(requestCode, grantResults)) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onDestroy() {
        if (::speech.isInitialized) speech.dispose()
        if (::vault.isInitialized) vault.dispose()
        worker.shutdownNow()
        super.onDestroy()
    }
}
