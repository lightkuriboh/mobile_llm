package dev.localchat.mobile_llm_app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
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
    private lateinit var health: SystemHealthMonitor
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
        ModelDownloadService.listener = { event ->
            runOnUiThread {
                runCatching { files.invokeMethod("downloadEvent", event) }
            }
        }
        files.setMethodCallHandler { call, result ->
            when (call.method) {
                "space" -> result.success(StatFs(filesDir.path).availableBytes)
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
                    ModelDownloadService.enqueue(
                        applicationContext,
                        ModelDownloadService.DownloadJob(
                            id = id,
                            label = label,
                            totalBytes = totalBytes,
                            files = specs,
                            rootDir = rootDir,
                        ),
                    )
                    result.success(true)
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
                    val uri = Uri.parse(requireNotNull(call.argument<String>("uri")))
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
        ModelDownloadService.listener = null
        if (::speech.isInitialized) speech.dispose()
        if (::vault.isInitialized) vault.dispose()
        worker.shutdownNow()
        super.onDestroy()
    }
}
