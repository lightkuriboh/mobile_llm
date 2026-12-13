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
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.StatFs
import android.util.Log
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Foreground Service (`dataSync`) that keeps model downloads running reliably
 * when the screen turns off or the user switches to other apps.
 *
 * Supports:
 * - Synchronized FIFO download queue (single artifacts & multi-file ONNX dirs)
 * - HTTP Range resume with `If-Range` validator & `HTTP 416` recovery + safe
 *   redirect handling (blocking HTTPS -> HTTP downgrades)
 * - Native SHA-256 verification and atomic rename upon completion
 * - Synchronized partial WakeLock + WifiLock held only while transfers run
 * - Throttled progress notification (>= 1 s) & Android 15 `onTimeout` handling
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
        private const val TAG = "PocketDownload"
        private const val CHANNEL_ID = "pocket_model_downloads"
        private const val NOTIFICATION_ID = 4107
        const val ACTION_START = "dev.localchat.mobile_llm_app.action.START_DOWNLOAD"
        const val ACTION_CANCEL_ACTIVE = "dev.localchat.mobile_llm_app.action.CANCEL_ACTIVE"
        private const val MAX_REDIRECTS = 10
        private const val UI_PROGRESS_INTERVAL_MS = 250L
        private const val NOTIFICATION_INTERVAL_MS = 1000L

        private val stateLock = Any()
        private val queue = ArrayDeque<DownloadJob>()
        private var activeJobRef: DownloadJob? = null
        private val activeState = AtomicReference<String>("idle")
        private val activeDownloaded = AtomicReference<Long>(0L)
        private val activeTotal = AtomicReference<Long>(0L)
        private val cancelActiveFlag = AtomicBoolean(false)
        private val currentConnection = AtomicReference<HttpURLConnection?>(null)
        private val disconnectExecutor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "PocketDownloadDisconnect").apply { isDaemon = true }
        }

        @Volatile
        var listener: ((Map<String, Any?>) -> Unit)? = null

        private fun disconnectAsync() {
            val conn = currentConnection.getAndSet(null) ?: return
            disconnectExecutor.execute {
                runCatching { conn.disconnect() }
            }
        }

        fun enqueue(context: Context, job: DownloadJob): Boolean {
            synchronized(stateLock) {
                if (activeJobRef?.id == job.id || queue.any { it.id == job.id }) {
                    return true
                }
                queue.addLast(job)
            }
            emit(
                mapOf(
                    "type" to "queued",
                    "id" to job.id,
                    "label" to job.label,
                    "downloadedBytes" to 0L,
                    "totalBytes" to job.totalBytes,
                )
            )
            return try {
                val intent = Intent(context, ModelDownloadService::class.java).setAction(ACTION_START)
                context.startForegroundService(intent)
                true
            } catch (e: Exception) {
                Log.e(TAG, "Unable to start foreground download service: ${e.message}", e)
                synchronized(stateLock) {
                    queue.removeAll { it.id == job.id }
                }
                emit(
                    mapOf(
                        "type" to "error",
                        "id" to job.id,
                        "code" to "downloadFailed",
                        "message" to (e.message ?: "Foreground service start blocked"),
                    )
                )
                false
            }
        }

        fun cancelJob(id: String?) {
            var cancelActive = false
            var removedId: String? = null
            synchronized(stateLock) {
                val active = activeJobRef
                if (id == null || (active != null && active.id == id)) {
                    if (active != null) {
                        cancelActiveFlag.set(true)
                        cancelActive = true
                    }
                } else {
                    val removed = queue.removeAll { it.id == id }
                    if (removed) removedId = id
                }
            }
            if (cancelActive) {
                disconnectAsync()
            } else if (removedId != null) {
                emit(mapOf("type" to "cancelled", "id" to removedId))
            }
        }

        fun cancelAll() {
            val pending = mutableListOf<String>()
            var cancelActive = false
            synchronized(stateLock) {
                while (queue.isNotEmpty()) {
                    pending.add(queue.removeFirst().id)
                }
                if (activeJobRef != null) {
                    cancelActiveFlag.set(true)
                    cancelActive = true
                }
            }
            for (id in pending) {
                emit(mapOf("type" to "cancelled", "id" to id))
            }
            if (cancelActive) {
                disconnectAsync()
            }
        }

        fun snapshot(): Map<String, Any?> {
            synchronized(stateLock) {
                val active = activeJobRef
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
        }

        private fun emit(event: Map<String, Any?>) {
            listener?.invoke(event)
        }
    }

    private val worker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PocketDownloadWorker").apply { isDaemon = true }
    }
    private val mainHandler = Handler(Looper.getMainLooper())
    private val lockGuard = Any()
    private val running = AtomicBoolean(false)
    @Volatile
    private var lastStartId: Int = -1
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        lastStartId = startId
        if (intent?.action == ACTION_CANCEL_ACTIVE) {
            cancelJob(null)
            val idle = synchronized(stateLock) { activeJobRef == null && queue.isEmpty() }
            if (idle) {
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelfResult(startId)
            }
            return START_NOT_STICKY
        }
        val (active, current) = synchronized(stateLock) { activeJobRef to (activeJobRef ?: queue.firstOrNull()) }
        val label = current?.label ?: "Preparing model download…"
        val downloaded = if (active != null) activeDownloaded.get() else 0L
        val total = if (active != null) activeTotal.get() else (current?.totalBytes ?: 0L)
        val verifying = active != null && activeState.get() == "verifying"
        startForegroundCompat(buildNotification(label, downloaded, total, verifying))
        pumpQueue()
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.w(TAG, "Foreground dataSync timeout reached (startId=$startId, type=$fgsType); cancelling active downloads")
        cancelAll()
        releaseLocks()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun startForegroundCompat(notification: Notification) {
        startForeground(
            NOTIFICATION_ID,
            notification,
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
        )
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
        synchronized(lockGuard) {
            if (wakeLock == null) {
                val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "PocketChat:ModelDownload").apply {
                    setReferenceCounted(false)
                    acquire(5L * 60L * 60L * 1000L)
                }
            }
            if (wifiLock == null) {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                wifiLock = wm?.createWifiLock(
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY,
                    "PocketChat:ModelWifi",
                )?.apply {
                    setReferenceCounted(false)
                    runCatching { acquire() }.onFailure { e ->
                        Log.w(TAG, "Failed acquiring WifiLock: ${e.message}")
                    }
                }
            }
        }
    }

    private fun releaseLocks() {
        synchronized(lockGuard) {
            runCatching {
                if (wakeLock?.isHeld == true) wakeLock?.release()
            }.onFailure { e -> Log.w(TAG, "Failed releasing WakeLock: ${e.message}") }
            wakeLock = null
            runCatching {
                if (wifiLock?.isHeld == true) wifiLock?.release()
            }.onFailure { e -> Log.w(TAG, "Failed releasing WifiLock: ${e.message}") }
            wifiLock = null
        }
    }

    private fun pumpQueue() {
        if (!running.compareAndSet(false, true)) return
        worker.execute {
            acquireLocks()
            try {
                while (true) {
                    val job = synchronized(stateLock) {
                        val next = queue.removeFirstOrNull()
                        if (next != null) {
                            cancelActiveFlag.set(false)
                            activeJobRef = next
                            activeState.set("downloading")
                            activeDownloaded.set(0L)
                            activeTotal.set(next.totalBytes)
                        } else {
                            activeJobRef = null
                            activeState.set("idle")
                            activeDownloaded.set(0L)
                            activeTotal.set(0L)
                        }
                        next
                    } ?: break
                    processJob(job)
                }
            } finally {
                val shouldStop: Boolean
                val stopId: Int
                synchronized(stateLock) {
                    activeJobRef = null
                    activeState.set("idle")
                    activeDownloaded.set(0L)
                    activeTotal.set(0L)
                    running.set(false)
                    shouldStop = queue.isEmpty()
                    stopId = lastStartId
                }
                if (shouldStop) {
                    releaseLocks()
                    mainHandler.post {
                        val stillEmpty = synchronized(stateLock) {
                            activeJobRef == null && queue.isEmpty() && !running.get()
                        }
                        if (stillEmpty) {
                            stopForeground(STOP_FOREGROUND_REMOVE)
                            if (stopId > 0) stopSelfResult(stopId) else stopSelf()
                        }
                    }
                } else {
                    pumpQueue()
                }
            }
        }
    }

    private fun processJob(job: DownloadJob) {
        var completedFilesBytes = 0L
        var stagedInitialBytes = 0L
        var resolvedTotal = job.totalBytes
        var lastUiEmitMs = 0L
        var lastNotifMs = 0L

        fun updateProgress(
            downloaded: Long,
            total: Long,
            verifying: Boolean,
            force: Boolean = false,
        ) {
            val effectiveTotal = maxOf(total, downloaded, 1L)
            activeDownloaded.set(downloaded)
            activeTotal.set(effectiveTotal)
            activeState.set(if (verifying) "verifying" else "downloading")
            val now = System.currentTimeMillis()
            if (force || verifying || now - lastNotifMs >= NOTIFICATION_INTERVAL_MS) {
                lastNotifMs = now
                notifyProgress(job.label, downloaded, effectiveTotal, verifying)
            }
            if (force || verifying || now - lastUiEmitMs >= UI_PROGRESS_INTERVAL_MS) {
                lastUiEmitMs = now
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
            var neededBytes = 0L
            for (spec in job.files) {
                val target = File(spec.targetPath)
                val stage = File(spec.stagePath)
                if (target.exists()) {
                    completedFilesBytes += target.length()
                } else {
                    val existing = if (stage.exists()) stage.length() else 0L
                    stagedInitialBytes += existing
                    if (spec.expectedBytes > 0) {
                        neededBytes += maxOf(0L, spec.expectedBytes - existing)
                    }
                }
            }
            if (neededBytes == 0L && job.totalBytes > completedFilesBytes + stagedInitialBytes) {
                neededBytes = job.totalBytes - completedFilesBytes - stagedInitialBytes
            }
            val rootFile = File(job.rootDir).apply { mkdirs() }
            val avail = StatFs(rootFile.path).availableBytes
            if (neededBytes > 0 && avail < neededBytes + 64L * 1024L * 1024L) {
                Log.w(TAG, "Insufficient space for ${job.id}: avail=$avail needed=$neededBytes")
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

            updateProgress(
                completedFilesBytes + stagedInitialBytes,
                resolvedTotal,
                verifying = false,
                force = true,
            )

            for (spec in job.files) {
                if (cancelActiveFlag.get()) throw CancelledException()
                val target = File(spec.targetPath)
                if (target.exists()) continue

                val stage = File(spec.stagePath)
                val etagFile = File("${spec.stagePath}.etag")
                target.parentFile?.mkdirs()
                stage.parentFile?.mkdirs()

                var offset = if (stage.exists()) stage.length() else 0L
                if (spec.expectedBytes > 0 && offset > spec.expectedBytes) {
                    stage.delete()
                    etagFile.delete()
                    offset = 0L
                }

                if (spec.expectedBytes <= 0 || offset < spec.expectedBytes) {
                    downloadFile(
                        urlString = spec.url,
                        stage = stage,
                        etagFile = etagFile,
                        initialOffset = offset,
                        expectedBytes = spec.expectedBytes,
                    ) { fileDownloaded, fileTotal, force ->
                        if (job.files.size == 1 && fileTotal > 0) {
                            resolvedTotal = maxOf(resolvedTotal, fileTotal)
                        }
                        updateProgress(
                            completedFilesBytes + fileDownloaded,
                            maxOf(resolvedTotal, completedFilesBytes + fileDownloaded),
                            verifying = false,
                            force = force,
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
                        force = true,
                    )
                    val digest = sha256File(stage)
                    if (cancelActiveFlag.get()) throw CancelledException()
                    if (!digest.equals(spec.expectedSha, ignoreCase = true)) {
                        stage.delete()
                        etagFile.delete()
                        throw VerificationException("SHA-256 mismatch for ${target.name}")
                    }
                }

                if (!stage.renameTo(target)) {
                    copyFileCancellable(stage, target)
                    stage.delete()
                }
                etagFile.delete()
                completedFilesBytes += target.length()
                updateProgress(
                    completedFilesBytes,
                    maxOf(resolvedTotal, completedFilesBytes),
                    verifying = false,
                    force = true,
                )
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
            Log.w(TAG, "Verification failed for ${job.id}: ${e.message}")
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
                Log.e(TAG, "Download failed for ${job.id}: ${e.message}", e)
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

    private fun copyFileCancellable(source: File, target: File) {
        val tempTarget = File("${target.path}.promoting")
        try {
            source.inputStream().buffered(256 * 1024).use { input ->
                FileOutputStream(tempTarget).buffered(256 * 1024).use { output ->
                    val buffer = ByteArray(256 * 1024)
                    while (true) {
                        if (cancelActiveFlag.get()) throw CancelledException()
                        val read = input.read(buffer)
                        if (read < 0) break
                        output.write(buffer, 0, read)
                    }
                    output.flush()
                }
            }
            if (!tempTarget.renameTo(target)) {
                throw IOException("Failed to promote copied file to ${target.name}")
            }
        } catch (e: Exception) {
            tempTarget.delete()
            throw e
        }
    }

    private fun openWithRedirects(
        initialUrl: String,
        offset: Long,
        ifRangeValidator: String?,
    ): HttpURLConnection {
        var current = initialUrl
        var redirects = 0
        var startedHttps = URI(initialUrl).scheme.equals("https", ignoreCase = true)
        while (redirects < MAX_REDIRECTS) {
            if (cancelActiveFlag.get()) throw CancelledException()
            val uri = URI(current)
            val scheme = uri.scheme?.lowercase(Locale.US)
            if (scheme != "https" && scheme != "http") {
                throw IOException("Unsupported URL scheme: $scheme")
            }
            if (startedHttps && scheme != "https") {
                throw IOException("Blocked insecure HTTPS to HTTP redirect")
            }
            if (scheme == "https") startedHttps = true
            val conn = (uri.toURL().openConnection() as? HttpURLConnection)
                ?: throw IOException("Non-HTTP connection for $current")
            conn.apply {
                instanceFollowRedirects = false
                connectTimeout = 20_000
                readTimeout = 30_000
                requestMethod = "GET"
                setRequestProperty("Accept-Encoding", "identity")
                setRequestProperty("User-Agent", "PocketChat/1.0 Android")
                if (offset > 0) {
                    setRequestProperty("Range", "bytes=$offset-")
                    if (!ifRangeValidator.isNullOrBlank()) {
                        setRequestProperty("If-Range", ifRangeValidator)
                    }
                }
            }
            currentConnection.set(conn)
            val code = try {
                conn.responseCode
            } catch (e: Exception) {
                runCatching { conn.disconnect() }
                currentConnection.compareAndSet(conn, null)
                throw e
            }
            if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
                val location = conn.getHeaderField("Location")
                runCatching { conn.disconnect() }
                currentConnection.compareAndSet(conn, null)
                if (location.isNullOrBlank()) {
                    throw IOException("Redirect $code without Location header")
                }
                current = uri.resolve(location).toString()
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
        etagFile: File,
        initialOffset: Long,
        expectedBytes: Long,
        onProgress: (downloaded: Long, total: Long, force: Boolean) -> Unit,
    ): Long {
        var offset = initialOffset
        val savedValidator = if (offset > 0 && etagFile.exists()) {
            runCatching { etagFile.readText().trim() }.getOrNull()?.takeIf { it.isNotEmpty() }
        } else {
            null
        }
        var conn = openWithRedirects(urlString, offset, savedValidator)
        try {
            var code = conn.responseCode
            if (code == 416 && offset > 0) {
                val contentRange = conn.getHeaderField("Content-Range")
                val remoteTotal = contentRange?.substringAfter('/')?.trim()?.toLongOrNull()
                conn.disconnect()
                currentConnection.compareAndSet(conn, null)
                if (remoteTotal != null && remoteTotal == offset) {
                    // Partial file is already 100% downloaded.
                    onProgress(offset, remoteTotal, true)
                    return offset
                }
                // Local partial file is out of sync; discard and restart from byte 0.
                stage.delete()
                etagFile.delete()
                offset = 0L
                conn = openWithRedirects(urlString, 0L, null)
                code = conn.responseCode
            }

            val contentRange = conn.getHeaderField("Content-Range")
            val resumed = offset > 0 &&
                code == 206 &&
                contentRange != null &&
                contentRange.startsWith("bytes $offset-")
            if (!resumed && code != 200) {
                throw IOException("Download returned HTTP $code")
            }

            // Persist ETag / Last-Modified validator for future If-Range resume integrity.
            val validator = conn.getHeaderField("ETag")?.takeIf { !it.startsWith("W/") }
                ?: conn.getHeaderField("Last-Modified")
            if (!validator.isNullOrBlank()) {
                runCatching { etagFile.writeText(validator) }
            }

            val contentLength = conn.contentLengthLong
            val fileTotal = when {
                expectedBytes > 0 -> expectedBytes
                resumed && contentLength > 0 -> offset + contentLength
                contentLength > 0 -> contentLength
                else -> 0L
            }
            var count = if (resumed) offset else 0L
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
                        onProgress(count, fileTotal, false)
                    }
                    output.flush()
                }
            }
            if (fileTotal > 0 && count < fileTotal) {
                throw IOException("Truncated stream: received $count of $fileTotal bytes")
            }
            onProgress(count, fileTotal, true)
            return count
        } finally {
            runCatching { conn.disconnect() }
            currentConnection.compareAndSet(conn, null)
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
        val pendingCount = synchronized(stateLock) { queue.size }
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
