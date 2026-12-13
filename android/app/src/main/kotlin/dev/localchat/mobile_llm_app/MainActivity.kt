package dev.localchat.mobile_llm_app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.StatFs
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

class MainActivity : FlutterActivity() {
    companion object {
        private const val TAG = "PocketMainActivity"
    }

    private val worker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PocketFileImport").apply { isDaemon = true }
    }
    private val spaceWorker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PocketSpaceCheck").apply { isDaemon = true }
    }
    private val activeCopyCancel = AtomicReference<AtomicBoolean?>(null)
    private lateinit var files: MethodChannel
    private lateinit var speech: SpeechBridge
    private lateinit var vault: ProprietaryVault
    private lateinit var health: SystemHealthMonitor
    private var downloadListener: ((Map<String, Any?>) -> Unit)? = null
    private class InvalidArtifact : Exception()
    private var picking: MethodChannel.Result? = null
    private var askedNotificationPermission = false

    private fun requestNotificationPermissionIfNeeded() {
        if (askedNotificationPermission || Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return
        }
        askedNotificationPermission = true
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 794)
        }
    }

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        val messenger = engine.dartExecutor.binaryMessenger
        speech = SpeechBridge(this).also { it.register(messenger) }
        vault = ProprietaryVault(this).also { it.register(messenger) }
        health = SystemHealthMonitor(this).also { it.register(messenger) }
        files = MethodChannel(messenger, "pocket/files")
        val myListener: (Map<String, Any?>) -> Unit = { event ->
            runOnUiThread {
                if (!isDestroyed) {
                    runCatching { files.invokeMethod("downloadEvent", event) }
                }
            }
        }
        downloadListener = myListener
        ModelDownloadService.listener = myListener
        files.setMethodCallHandler { call, result ->
            when (call.method) {
                "space" -> {
                    val path = filesDir.path
                    spaceWorker.execute {
                        try {
                            val avail = StatFs(path).availableBytes
                            runOnUiThread { runCatching { result.success(avail) } }
                        } catch (e: Exception) {
                            Log.w(TAG, "StatFs failed: ${e.message}")
                            runOnUiThread { runCatching { result.error("spaceFailed", e.message, null) } }
                        }
                    }
                }
                "enqueueDownload" -> {
                    val id = call.argument<String>("id")
                    val label = call.argument<String>("label") ?: id ?: "Model"
                    val totalBytes = call.argument<Number>("totalBytes")?.toLong() ?: 0L
                    val rootDir = call.argument<String>("rootDir") ?: filesDir.path
                    @Suppress("UNCHECKED_CAST")
                    val rawFiles = call.argument<List<Map<String, Any?>>>("files")
                    if (id.isNullOrBlank() || rawFiles.isNullOrEmpty()) {
                        result.error("downloadFailed", "Invalid download job payload", null)
                        return@setMethodCallHandler
                    }
                    val specs = rawFiles.mapNotNull { entry ->
                        val url = entry["url"] as? String ?: return@mapNotNull null
                        val stagePath = entry["stagePath"] as? String ?: return@mapNotNull null
                        val targetPath = entry["targetPath"] as? String ?: return@mapNotNull null
                        val expectedBytes = (entry["expectedBytes"] as? Number)?.toLong() ?: 0L
                        val expectedSha = entry["expectedSha"] as? String
                        ModelDownloadService.FileSpec(
                            url = url,
                            stagePath = stagePath,
                            targetPath = targetPath,
                            expectedBytes = expectedBytes,
                            expectedSha = expectedSha,
                        )
                    }
                    if (specs.isEmpty()) {
                        result.error("downloadFailed", "Empty download file list", null)
                        return@setMethodCallHandler
                    }
                    requestNotificationPermissionIfNeeded()
                    val enqueued = ModelDownloadService.enqueue(
                        applicationContext,
                        ModelDownloadService.DownloadJob(
                            id = id,
                            label = label,
                            totalBytes = totalBytes,
                            files = specs,
                            rootDir = rootDir,
                        ),
                    )
                    result.success(enqueued)
                }
                "cancelDownload" -> {
                    ModelDownloadService.cancelJob(call.argument<String>("id"))
                    result.success(null)
                }
                "cancelAllDownloads" -> {
                    ModelDownloadService.cancelAll()
                    result.success(null)
                }
                "downloadStatus" -> result.success(ModelDownloadService.snapshot())
                "pick" -> {
                    if (picking != null) {
                        result.error("importFailed", "Picker already open", null)
                        return@setMethodCallHandler
                    }
                    picking = result
                    try {
                        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            type = "*/*"
                            addCategory(Intent.CATEGORY_OPENABLE)
                        }, 792)
                    } catch (e: Exception) {
                        picking = null
                        Log.w(TAG, "Document picker failed to launch: ${e.message}")
                        result.error("importFailed", e.message, null)
                    }
                }
                "cancel" -> {
                    activeCopyCancel.get()?.set(true)
                    result.success(null)
                }
                "copy", "copyAdapter" -> {
                    val isAdapter = call.method == "copyAdapter"
                    val uriStr = call.argument<String>("uri")
                    val destStr = call.argument<String>("destination")
                    val sha = if (isAdapter) null else call.argument<String>("sha")
                    val size = call.argument<Number>("bytes")?.toLong()
                    if (uriStr.isNullOrBlank() || destStr.isNullOrBlank() || size == null || (!isAdapter && sha == null)) {
                        result.error("importFailed", "Missing required copy parameters", null)
                        return@setMethodCallHandler
                    }
                    val token = AtomicBoolean(false)
                    if (!activeCopyCancel.compareAndSet(null, token)) {
                        result.error("importFailed", "Another file import is already running", null)
                        return@setMethodCallHandler
                    }
                    val uri = Uri.parse(uriStr)
                    val dest = File(destStr)
                    val alternateSize = call.argument<Number>("alternateBytes")?.toLong()
                    val alternateSha = call.argument<String>("alternateSha")
                    val maximumSize = maxOf(size, alternateSize ?: size)
                    worker.execute {
                        try {
                            dest.parentFile?.mkdirs()
                            val digest = MessageDigest.getInstance("SHA-256")
                            var total = 0L
                            var last = 0L
                            val stream = contentResolver.openInputStream(uri)
                                ?: throw IllegalStateException("Unable to open selected document URI")
                            stream.use { input ->
                                dest.outputStream().buffered().use { output ->
                                    val buffer = ByteArray(1024 * 1024)
                                    while (true) {
                                        check(!token.get()) { "Import cancelled" }
                                        val n = input.read(buffer)
                                        if (n < 0) break
                                        total += n
                                        if (total > maximumSize) throw InvalidArtifact()
                                        output.write(buffer, 0, n)
                                        digest.update(buffer, 0, n)
                                        if (total - last >= 16L * 1024 * 1024) {
                                            last = total
                                            val copied = total
                                            runOnUiThread {
                                                if (!isDestroyed) {
                                                    runCatching { files.invokeMethod("progress", copied) }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            val actual = digest.digest().joinToString("") { "%02x".format(it) }
                            val primary = total == size && actual == sha
                            val alternate = total == alternateSize && actual == alternateSha
                            if (!isAdapter && !primary && !alternate) throw InvalidArtifact()
                            runOnUiThread { runCatching { result.success(if (isAdapter) actual else null) } }
                        } catch (e: Exception) {
                            dest.delete()
                            val code = when {
                                e !is InvalidArtifact -> "importFailed"
                                isAdapter -> "invalidLoraAdapter"
                                else -> "invalidWeightFile"
                            }
                            if (!token.get()) {
                                Log.w(TAG, "Import failed [$code]: ${e.message}")
                            }
                            runOnUiThread { runCatching { result.error(code, e.message, null) } }
                        } finally {
                            activeCopyCancel.compareAndSet(token, null)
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
        val currentListener = downloadListener
        if (currentListener != null && ModelDownloadService.listener === currentListener) {
            ModelDownloadService.listener = null
        }
        downloadListener = null
        picking?.success(null)
        picking = null
        activeCopyCancel.get()?.set(true)
        if (::files.isInitialized) files.setMethodCallHandler(null)
        if (::health.isInitialized) health.dispose()
        if (::speech.isInitialized) speech.dispose()
        if (::vault.isInitialized) vault.dispose()
        worker.shutdownNow()
        spaceWorker.shutdownNow()
        super.onDestroy()
    }
}
