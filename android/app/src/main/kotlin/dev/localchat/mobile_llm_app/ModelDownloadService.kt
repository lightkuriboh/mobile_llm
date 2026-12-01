package dev.localchat.mobile_llm_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.StatFs
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Foreground Service (`dataSync`) that keeps model downloads running reliably
 * when the screen turns off or the user switches to other apps.
 *
 * Supports:
 * - Native FIFO download queue (single artifacts & multi-file ONNX directories)
 * - HTTP Range resume across restarts/disconnects + explicit redirect handling
 * - Native SHA-256 verification and atomic rename upon completion
 * - Partial WakeLock + WifiLock held only while transfers are active
 * - Low-priority progress notification with Cancel action
 */
class ModelDownloadService : Service() {

    data class FileSpec(
        val url: String,
        val stagePath: String,
        val targetPath: String,
        val expectedBytes: Long,
        val expectedSha: String?,
    )

    data class DownloadJob(
        val id: String,
        val label: String,
        val totalBytes: Long,
        val files: List<FileSpec>,
        val rootDir: String,
    )

    companion object {
        private const val CHANNEL_ID = "pocket_model_downloads"
        private const val NOTIFICATION_ID = 4107
        const val ACTION_START = "dev.localchat.mobile_llm_app.action.START_DOWNLOAD"
        const val ACTION_CANCEL_ACTIVE = "dev.localchat.mobile_llm_app.action.CANCEL_ACTIVE"
        private const val MAX_REDIRECTS = 10

        private val queue = ConcurrentLinkedQueue<DownloadJob>()
        private val activeJob = AtomicReference<DownloadJob?>(null)
        private val activeState = AtomicReference<String>("idle")
        private val activeDownloaded = AtomicReference<Long>(0L)
        private val activeTotal = AtomicReference<Long>(0L)
        private val cancelActiveFlag = AtomicBoolean(false)
        private val currentConnection = AtomicReference<HttpURLConnection?>(null)

        @Volatile
        var listener: ((Map<String, Any?>) -> Unit)? = null

        fun enqueue(context: Context, job: DownloadJob) {
            if (activeJob.get()?.id == job.id || queue.any { it.id == job.id }) {
                return
            }
            queue.add(job)
            emit(
                mapOf(
                    "type" to "queued",
                    "id" to job.id,
                    "label" to job.label,
                    "downloadedBytes" to 0L,
                    "totalBytes" to job.totalBytes,
                )
            )
            val intent = Intent(context, ModelDownloadService::class.java).setAction(ACTION_START)
            context.startForegroundService(intent)
        }

        fun cancelJob(id: String?) {
            val active = activeJob.get()
            if (id == null || (active != null && active.id == id)) {
                cancelActiveFlag.set(true)
                runCatching { currentConnection.get()?.disconnect() }
                return
            }
            val removed = queue.removeIf { it.id == id }
            if (removed) {
                emit(mapOf("type" to "cancelled", "id" to id))
            }
        }

        fun cancelAll() {
            val pending = mutableListOf<String>()
            while (true) {
                val next = queue.poll() ?: break
                pending.add(next.id)
            }
            for (id in pending) {
                emit(mapOf("type" to "cancelled", "id" to id))
            }
            if (activeJob.get() != null) {
                cancelActiveFlag.set(true)
                runCatching { currentConnection.get()?.disconnect() }
            }
        }

        fun snapshot(): Map<String, Any?> {
            val active = activeJob.get()
            return mapOf(
                "active" to active?.let {
                    mapOf(
                        "id" to it.id,
                        "label" to it.label,
                        "state" to activeState.get(),
                        "downloadedBytes" to activeDownloaded.get(),
                        "totalBytes" to activeTotal.get(),
                    )
                },
                "queued" to queue.map {
                    mapOf(
                        "id" to it.id,
                        "label" to it.label,
                        "totalBytes" to it.totalBytes,
                    )
                },
            )
        }

        private fun emit(event: Map<String, Any?>) {
            listener?.invoke(event)
        }
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val running = AtomicBoolean(false)
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_CANCEL_ACTIVE) {
            cancelJob(null)
            return START_NOT_STICKY
        }
        val active = activeJob.get()
        val current = active ?: queue.peek()
        val label = current?.label ?: "Preparing model download…"
        val downloaded = if (active != null) activeDownloaded.get() else 0L
        val total = if (active != null) activeTotal.get() else (current?.totalBytes ?: 0L)
        val verifying = active != null && activeState.get() == "verifying"
        startForegroundCompat(buildNotification(label, downloaded, total, verifying))
        pumpQueue()
        return START_NOT_STICKY
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun ensureChannel() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Model downloads",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "Background downloads for offline LLM weights and projectors"
                setShowBadge(false)
                setSound(null, null)
            }
            nm.createNotificationChannel(channel)
        }
    }

    private fun acquireLocks() {
        if (wakeLock == null) {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "PocketChat:ModelDownload").apply {
                setReferenceCounted(false)
                acquire(6L * 60L * 60L * 1000L)
            }
        }
        if (wifiLock == null) {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wm?.createWifiLock(mode, "PocketChat:ModelWifi")?.apply {
                setReferenceCounted(false)
                runCatching { acquire() }
            }
        }
    }

    private fun releaseLocks() {
        runCatching {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        }
        wakeLock = null
        runCatching {
            if (wifiLock?.isHeld == true) wifiLock?.release()
        }
        wifiLock = null
    }

    private fun pumpQueue() {
        if (!running.compareAndSet(false, true)) return
        worker.execute {
            acquireLocks()
            try {
                while (true) {
                    val job = queue.poll() ?: break
                    processJob(job)
                }
            } finally {
                activeJob.set(null)
                activeState.set("idle")
                activeDownloaded.set(0L)
                activeTotal.set(0L)
                running.set(false)
                if (queue.isEmpty()) {
                    releaseLocks()
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                } else {
                    pumpQueue()
                }
            }
        }
    }

    private fun processJob(job: DownloadJob) {
        cancelActiveFlag.set(false)
        activeJob.set(job)
        activeState.set("downloading")
        activeDownloaded.set(0L)
        activeTotal.set(job.totalBytes)

        var completedFilesBytes = 0L
        var resolvedTotal = job.totalBytes
        var lastNotifyMs = 0L

        fun updateProgress(downloaded: Long, total: Long, verifying: Boolean) {
            val effectiveTotal = maxOf(total, downloaded, 1L)
            activeDownloaded.set(downloaded)
            activeTotal.set(effectiveTotal)
            activeState.set(if (verifying) "verifying" else "downloading")
            val now = System.currentTimeMillis()
            if (verifying || now - lastNotifyMs >= 250L || downloaded >= effectiveTotal) {
                lastNotifyMs = now
                notifyProgress(job.label, downloaded, effectiveTotal, verifying)
                emit(
                    mapOf(
                        "type" to if (verifying) "verifying" else "progress",
                        "id" to job.id,
                        "downloadedBytes" to downloaded,
                        "totalBytes" to effectiveTotal,
                    )
                )
            }
        }

        try {
            // Compute already-completed bytes for resume on multi-file ONNX jobs.
            var neededBytes = 0L
            for (spec in job.files) {
                val target = File(spec.targetPath)
                val stage = File(spec.stagePath)
                if (target.exists()) {
                    completedFilesBytes += target.length()
                } else if (spec.expectedBytes > 0) {
                    val existing = if (stage.exists()) stage.length() else 0L
                    neededBytes += maxOf(0L, spec.expectedBytes - existing)
                }
            }
            if (neededBytes == 0L && job.totalBytes > completedFilesBytes) {
                neededBytes = job.totalBytes - completedFilesBytes
            }
            val rootFile = File(job.rootDir).apply { mkdirs() }
            val avail = StatFs(rootFile.path).availableBytes
            if (neededBytes > 0 && avail < neededBytes + 64L * 1024L * 1024L) {
                emit(
                    mapOf(
                        "type" to "error",
                        "id" to job.id,
                        "code" to "notEnoughSpace",
                        "message" to "Not enough free storage",
                    )
                )
                return
            }

            updateProgress(completedFilesBytes, resolvedTotal, verifying = false)

            for (spec in job.files) {
                if (cancelActiveFlag.get()) throw CancelledException()
                val target = File(spec.targetPath)
                if (target.exists()) continue

                val stage = File(spec.stagePath)
                target.parentFile?.mkdirs()
                stage.parentFile?.mkdirs()

                var offset = if (stage.exists()) stage.length() else 0L
                if (spec.expectedBytes > 0 && offset > spec.expectedBytes) {
                    stage.delete()
                    offset = 0L
                }

                if (spec.expectedBytes <= 0 || offset < spec.expectedBytes) {
                    offset = downloadFile(
                        urlString = spec.url,
                        stage = stage,
                        initialOffset = offset,
                        expectedBytes = spec.expectedBytes,
                    ) { fileDownloaded, fileTotal ->
                        if (job.files.size == 1 && fileTotal > 0) {
                            resolvedTotal = maxOf(resolvedTotal, fileTotal)
                        }
                        updateProgress(
                            completedFilesBytes + fileDownloaded,
                            maxOf(resolvedTotal, completedFilesBytes + fileDownloaded),
                            verifying = false,
                        )
                    }
                }

                if (cancelActiveFlag.get()) throw CancelledException()
                if (spec.expectedBytes > 0 && stage.length() < spec.expectedBytes) {
                    throw IOException("Truncated download: ${stage.length()} < ${spec.expectedBytes}")
                }

                if (!spec.expectedSha.isNullOrEmpty()) {
                    updateProgress(
                        completedFilesBytes + stage.length(),
                        maxOf(resolvedTotal, completedFilesBytes + stage.length()),
                        verifying = true,
                    )
                    val digest = sha256File(stage)
                    if (cancelActiveFlag.get()) throw CancelledException()
                    if (!digest.equals(spec.expectedSha, ignoreCase = true)) {
                        stage.delete()
                        throw VerificationException("SHA-256 mismatch for ${target.name}")
                    }
                }

                if (target.exists()) target.delete()
                if (!stage.renameTo(target)) {
                    stage.copyTo(target, overwrite = true)
                    stage.delete()
                }
                completedFilesBytes += target.length()
                updateProgress(completedFilesBytes, maxOf(resolvedTotal, completedFilesBytes), verifying = false)
            }

            emit(
                mapOf(
                    "type" to "complete",
                    "id" to job.id,
                    "downloadedBytes" to completedFilesBytes,
                    "totalBytes" to maxOf(resolvedTotal, completedFilesBytes),
                )
            )
        } catch (_: CancelledException) {
            emit(mapOf("type" to "cancelled", "id" to job.id))
        } catch (e: VerificationException) {
            emit(
                mapOf(
                    "type" to "error",
                    "id" to job.id,
                    "code" to "verificationFailed",
                    "message" to e.message,
                )
            )
        } catch (e: Exception) {
            if (cancelActiveFlag.get()) {
                emit(mapOf("type" to "cancelled", "id" to job.id))
            } else {
                emit(
                    mapOf(
                        "type" to "error",
                        "id" to job.id,
                        "code" to "downloadFailed",
                        "message" to (e.message ?: e.javaClass.simpleName),
                    )
                )
            }
        } finally {
            currentConnection.set(null)
        }
    }

    private fun openWithRedirects(initialUrl: String, offset: Long): HttpURLConnection {
        var current = initialUrl
        var redirects = 0
        while (redirects < MAX_REDIRECTS) {
            if (cancelActiveFlag.get()) throw CancelledException()
            val conn = (URL(current).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                connectTimeout = 20_000
                readTimeout = 30_000
                requestMethod = "GET"
                setRequestProperty("Accept-Encoding", "identity")
                setRequestProperty("User-Agent", "PocketChat/1.0 Android")
                if (offset > 0) {
                    setRequestProperty("Range", "bytes=$offset-")
                }
            }
            currentConnection.set(conn)
            val code = conn.responseCode
            if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
                val location = conn.getHeaderField("Location")
                conn.disconnect()
                if (location.isNullOrBlank()) {
                    throw IOException("Redirect $code without Location header")
                }
                current = URL(URL(current), location).toString()
                redirects++
                continue
            }
            return conn
        }
        throw IOException("Too many HTTP redirects")
    }

    private fun downloadFile(
        urlString: String,
        stage: File,
        initialOffset: Long,
        expectedBytes: Long,
        onProgress: (downloaded: Long, total: Long) -> Unit,
    ): Long {
        val conn = openWithRedirects(urlString, initialOffset)
        try {
            val code = conn.responseCode
            val contentRange = conn.getHeaderField("Content-Range")
            val resumed = initialOffset > 0 &&
                code == 206 &&
                contentRange != null &&
                contentRange.startsWith("bytes $initialOffset-")
            if (!resumed && code != 200) {
                throw IOException("Download returned HTTP $code")
            }
            val contentLength = conn.contentLengthLong
            val fileTotal = when {
                expectedBytes > 0 -> expectedBytes
                resumed && contentLength > 0 -> initialOffset + contentLength
                contentLength > 0 -> contentLength
                else -> 0L
            }
            var count = if (resumed) initialOffset else 0L
            conn.inputStream.use { input ->
                FileOutputStream(stage, resumed).buffered(64 * 1024).use { output ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        if (cancelActiveFlag.get()) throw CancelledException()
                        val read = input.read(buffer)
                        if (read < 0) break
                        count += read
                        if (expectedBytes > 0 && count > expectedBytes) {
                            throw VerificationException("Downloaded size exceeded expected $expectedBytes bytes")
                        }
                        output.write(buffer, 0, read)
                        onProgress(count, fileTotal)
                    }
                    output.flush()
                }
            }
            onProgress(count, fileTotal)
            return count
        } finally {
            conn.disconnect()
            currentConnection.set(null)
        }
    }

    private fun sha256File(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().buffered(256 * 1024).use { input ->
            val buffer = ByteArray(256 * 1024)
            while (true) {
                if (cancelActiveFlag.get()) throw CancelledException()
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun notifyProgress(label: String, downloaded: Long, total: Long, verifying: Boolean) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIFICATION_ID, buildNotification(label, downloaded, total, verifying))
    }

    private fun buildNotification(
        label: String,
        downloaded: Long,
        total: Long,
        verifying: Boolean,
    ): Notification {
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPending = PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val cancelIntent = Intent(this, ModelDownloadService::class.java).setAction(ACTION_CANCEL_ACTIVE)
        val cancelPending = PendingIntent.getService(
            this,
            1,
            cancelIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val pendingCount = queue.size
        val title = if (pendingCount > 0) {
            "Downloading $label (+$pendingCount queued)"
        } else {
            "Downloading $label"
        }
        val pct = if (total > 0) ((downloaded * 100.0) / total).coerceIn(0.0, 100.0) else 0.0
        val text = if (verifying) {
            "Verifying checksum…"
        } else if (total > 0) {
            "${formatSize(downloaded)} / ${formatSize(total)} (${pct.toInt()}%)"
        } else {
            formatSize(downloaded)
        }
        val cancelAction = Notification.Action.Builder(
            null,
            "Cancel",
            cancelPending,
        ).build()

        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(contentPending)
            .addAction(cancelAction)
            .setProgress(1000, if (verifying || total <= 0) 0 else (pct * 10).toInt(), verifying || total <= 0)
            .build()
    }

    private fun formatSize(bytes: Long): String {
        val gb = 1024.0 * 1024.0 * 1024.0
        val mb = 1024.0 * 1024.0
        return if (bytes >= gb) {
            String.format(Locale.US, "%.2f GiB", bytes / gb)
        } else {
            String.format(Locale.US, "%.1f MiB", bytes / mb)
        }
    }

    override fun onDestroy() {
        releaseLocks()
        worker.shutdownNow()
        super.onDestroy()
    }

    private class CancelledException : Exception()
    private class VerificationException(message: String) : Exception(message)
}
