package dev.localchat.mobile_llm_app

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.system.Os
import android.system.OsConstants
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Low-overhead native system health telemetry sampler (`pocket/health`).
 *
 * All `/proc`, `/sys`, and Binder IPC work runs off the UI thread on a single
 * dedicated worker executor so 500 ms telemetry sampling never stalls Flutter
 * rendering:
 * - App RSS & peak HWM (`/proc/self/status`)
 * - Device RAM used / left / total (`ActivityManager.getMemoryInfo`)
 * - CPU utilization (`%`): prefers `/proc/stat` system delta (caching SELinux
 *   denial after first miss), falling back to core-normalized `/proc/self/stat`
 *   delta with a 50 ms minimum window guard to avoid t=0 quantization spikes.
 * - GPU utilization (`%`): read-only probe of Adreno (`kgsl-3d0`), Mali,
 *   PowerVR, and devfreq `load` nodes (never misreporting frequency ratios as
 *   utilization; returns `null` honestly when restricted).
 * - Google Pixel Tensor TPU/EdgeTPU (`%`): read-only probe returning `null`
 *   when restricted.
 * - Thermal status & battery temperature (`°C`).
 */
class SystemHealthMonitor(activity: Activity) {

    companion object {
        private const val TAG = "PocketHealth"
        private const val MIN_CPU_DELTA_MS = 50L
        private val AT_OR_WS_RE = Regex("[@\\s]+")
    }

    private val appContext: Context = activity.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "PocketHealthWorker").apply { isDaemon = true }
    }
    private val disposed = AtomicBoolean(false)

    private var lastProcTicks: Long? = null
    private var lastWallMs: Long? = null
    private var lastSysTotal: Long? = null
    private var lastSysIdle: Long? = null
    private var procStatBlocked = false

    private val clkTck: Long = runCatching {
        Os.sysconf(OsConstants._SC_CLK_TCK)
    }.getOrDefault(100L).coerceAtLeast(1L)

    private val isGooglePixel: Boolean by lazy {
        val m = Build.MANUFACTURER.lowercase(Locale.US)
        val b = Build.BRAND.lowercase(Locale.US)
        val model = Build.MODEL.lowercase(Locale.US)
        val soc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            Build.SOC_MODEL.lowercase(Locale.US)
        } else {
            Build.HARDWARE.lowercase(Locale.US)
        }
        m == "google" || b == "google" || model.contains("pixel") ||
            soc.contains("tensor") || soc.startsWith("gs1") || soc.startsWith("gs2") ||
            soc.contains("zuma") || soc.contains("laguna")
    }

    private val pixelTpuDetected: Boolean by lazy {
        val deviceNodes = listOf(
            "/dev/edgetpu",
            "/dev/edgetpu-soc",
            "/sys/class/edgetpu",
            "/sys/devices/platform/1ce00000.edgetpu",
            "/sys/devices/platform/1ab00000.edgetpu",
        )
        deviceNodes.any { File(it).exists() } || discoverDevfreqLoadFile(listOf("tpu", "edgetpu", "npu")) != null
    }

    private var gpuProbeInitialized = false
    private var gpuPercentFile: File? = null
    private var gpuBusyPairFile: File? = null
    private var gpuDevfreqLoadFile: File? = null

    private var tpuProbeInitialized = false
    private var tpuPercentFile: File? = null
    private var tpuDevfreqLoadFile: File? = null

    private var channel: MethodChannel? = null

    fun register(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "pocket/health").also {
            it.setMethodCallHandler(::handle)
        }
    }

    fun dispose() {
        if (!disposed.compareAndSet(false, true)) return
        channel?.setMethodCallHandler(null)
        channel = null
        worker.shutdownNow()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (disposed.get()) {
            result.error("disposed", "SystemHealthMonitor disposed", null)
            return
        }
        when (call.method) {
            "resetBaseline" -> submitAsync(result) {
                resetBaseline()
                null
            }
            "sample" -> submitAsync(result) { captureSample() }
            else -> result.notImplemented()
        }
    }

    private fun submitAsync(result: MethodChannel.Result, block: () -> Any?) {
        try {
            worker.execute {
                if (disposed.get()) return@execute
                try {
                    val payload = block()
                    postMain { runCatching { result.success(payload) } }
                } catch (e: Exception) {
                    Log.w(TAG, "Telemetry worker failure: ${e.message}")
                    postMain { runCatching { result.error("healthFailed", e.message, null) } }
                }
            }
        } catch (e: RejectedExecutionException) {
            result.error("disposed", e.message, null)
        }
    }

    private fun postMain(action: () -> Unit) {
        if (!disposed.get()) {
            mainHandler.post {
                if (!disposed.get()) action()
            }
        }
    }

    private fun resetBaseline() {
        lastProcTicks = readSelfCpuTicks()
        lastWallMs = SystemClock.elapsedRealtime()
        val sys = readSystemCpuTotals()
        lastSysTotal = sys?.first
        lastSysIdle = sys?.second
    }

    private fun captureSample(): Map<String, Any?> {
        val memProc = DeviceTelemetry.readProcessMemoryKb()
        val am = appContext.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val memInfo = ActivityManager.MemoryInfo()
        am.getMemoryInfo(memInfo)
        val totalRamMb = memInfo.totalMem / (1024.0 * 1024.0)
        val availRamMb = memInfo.availMem / (1024.0 * 1024.0)
        val usedRamMb = (totalRamMb - availRamMb).coerceAtLeast(0.0)

        val (cpuPercent, cpuSource) = readCpuPercent()
        val gpuPercent = readGpuPercent()
        val tpuPercent = if (isGooglePixel || pixelTpuDetected) readTpuPercent() else null

        val out = mutableMapOf<String, Any?>(
            "appRssMb" to (memProc.rssKb / 1024.0),
            "peakRssMb" to (memProc.hwmKb / 1024.0),
            "deviceUsedRamMb" to usedRamMb,
            "deviceAvailRamMb" to availRamMb,
            "deviceTotalRamMb" to totalRamMb,
            "cpuPercent" to cpuPercent,
            "cpuSource" to cpuSource,
            "gpuPercent" to gpuPercent,
            "tpuPercent" to tpuPercent,
            "isGooglePixel" to isGooglePixel,
            "pixelTpuDetected" to pixelTpuDetected,
            "thermalStatus" to DeviceTelemetry.readThermalStatus(appContext),
        )
        DeviceTelemetry.readBatteryTempC(appContext)?.let { out["batteryTempC"] = it }
        return out
    }

    private fun readCpuPercent(): Pair<Double?, String> {
        val sys = readSystemCpuTotals()
        if (sys != null) {
            val prevTotal = lastSysTotal
            val prevIdle = lastSysIdle
            lastSysTotal = sys.first
            lastSysIdle = sys.second
            if (prevTotal != null && prevIdle != null) {
                val deltaTotal = sys.first - prevTotal
                val deltaIdle = sys.second - prevIdle
                if (deltaTotal > 0) {
                    val busy = ((deltaTotal - deltaIdle).toDouble() / deltaTotal.toDouble()) * 100.0
                    return Pair(busy.coerceIn(0.0, 100.0), "system")
                }
            }
            // Do not mix process fallback into a system-CPU session when deltaTotal == 0.
            return Pair(null, "system")
        }

        val nowMs = SystemClock.elapsedRealtime()
        val nowTicks = readSelfCpuTicks()
        val prevTicks = lastProcTicks
        val prevWall = lastWallMs
        if (nowTicks != null && prevTicks != null && prevWall != null) {
            val deltaWallMs = nowMs - prevWall
            if (deltaWallMs < MIN_CPU_DELTA_MS) {
                return Pair(null, "process")
            }
            lastProcTicks = nowTicks
            lastWallMs = nowMs
            val deltaTicks = (nowTicks - prevTicks).coerceAtLeast(0L)
            val cpuCores = Runtime.getRuntime().availableProcessors().coerceAtLeast(1)
            val cpuMs = (deltaTicks * 1000.0) / clkTck.toDouble()
            val pct = (cpuMs / (deltaWallMs.toDouble() * cpuCores.toDouble())) * 100.0
            return Pair(pct.coerceIn(0.0, 100.0), "process")
        }
        lastProcTicks = nowTicks
        lastWallMs = nowMs
        return Pair(null, "process")
    }

    private fun readSelfCpuTicks(): Long? {
        return runCatching {
            val raw = File("/proc/self/stat").readText()
            val closeParen = raw.lastIndexOf(')')
            if (closeParen < 0 || closeParen + 2 > raw.length) return null
            val fields = raw.substring(closeParen + 2).trim().split(DeviceTelemetry.WHITESPACE_RE)
            // After ')': index 0 is state (field 3), so utime (field 14) is 11 and stime (field 15) is 12.
            if (fields.size < 13) return null
            val utime = fields[11].toLongOrNull() ?: return null
            val stime = fields[12].toLongOrNull() ?: return null
            utime + stime
        }.getOrNull()
    }

    private fun readSystemCpuTotals(): Pair<Long, Long>? {
        if (procStatBlocked) return null
        return try {
            val line = File("/proc/stat").bufferedReader().use { it.readLine() } ?: return null
            if (!line.startsWith("cpu ")) return null
            val parts = line.substring(4).trim().split(DeviceTelemetry.WHITESPACE_RE).mapNotNull { it.toLongOrNull() }
            if (parts.size < 4) return null
            // Exclude guest (index 8) and guest_nice (index 9) which are already accounted for in user/nice.
            val total = parts.take(8).sum()
            val idle = parts[3] + (parts.getOrNull(4) ?: 0L)
            Pair(total, idle)
        } catch (_: Exception) {
            // Android 11+ SELinux typically blocks /proc/stat; cache denial to avoid per-tick exceptions.
            procStatBlocked = true
            null
        }
    }

    private fun readGpuPercent(): Double? {
        if (!gpuProbeInitialized) {
            gpuProbeInitialized = true
            val directCandidates = listOf(
                "/sys/class/kgsl/kgsl-3d0/gpu_busy_percentage",
                "/sys/kernel/gpu/gpu_busy",
                "/sys/class/misc/mali0/device/utilization",
                "/sys/devices/platform/mali0/utilization",
                "/sys/devices/platform/1c500000.mali/utilization",
                "/sys/devices/platform/1f000000.mali/utilization",
                "/sys/devices/platform/28000000.mali/utilization",
            )
            gpuPercentFile = directCandidates.map { File(it) }.firstOrNull { isReadableNumber(it) }
            if (gpuPercentFile == null) {
                val kgslBusy = File("/sys/class/kgsl/kgsl-3d0/gpubusy")
                if (kgslBusy.canRead()) gpuBusyPairFile = kgslBusy
            }
            if (gpuPercentFile == null && gpuBusyPairFile == null) {
                gpuDevfreqLoadFile = discoverDevfreqLoadFile(listOf("gpu", "mali", "kgsl", "pvr", "powervr"))
            }
        }

        gpuPercentFile?.let { return readPercentageFile(it) }
        gpuBusyPairFile?.let { file ->
            return runCatching {
                // Qualcomm kgsl-3d0/gpubusy resets its busy/total counters on each read.
                val parts = file.readText().trim().split(DeviceTelemetry.WHITESPACE_RE).mapNotNull { it.toLongOrNull() }
                if (parts.size < 2) return null
                val busy = parts[0]
                val total = parts[1]
                if (total > 0) ((busy.toDouble() / total.toDouble()) * 100.0).coerceIn(0.0, 100.0) else null
            }.getOrNull()
        }
        gpuDevfreqLoadFile?.let { return readPercentageFile(it) }
        return null
    }

    private fun readTpuPercent(): Double? {
        if (!tpuProbeInitialized) {
            tpuProbeInitialized = true
            val directCandidates = listOf(
                "/sys/class/edgetpu/edgetpu-soc/utilization",
                "/sys/class/edgetpu/edgetpu-soc/busy",
                "/sys/devices/platform/1ce00000.edgetpu/utilization",
                "/sys/devices/platform/1ab00000.edgetpu/utilization",
            )
            tpuPercentFile = directCandidates.map { File(it) }.firstOrNull { isReadableNumber(it) }
            if (tpuPercentFile == null) {
                tpuDevfreqLoadFile = discoverDevfreqLoadFile(listOf("tpu", "edgetpu", "npu"))
            }
        }
        tpuPercentFile?.let { return readPercentageFile(it) }
        tpuDevfreqLoadFile?.let { return readPercentageFile(it) }
        return null
    }

    private fun discoverDevfreqLoadFile(keywords: List<String>): File? {
        return runCatching {
            val base = File("/sys/class/devfreq")
            val entries = base.listFiles() ?: return null
            entries.firstNotNullOfOrNull { dir ->
                val name = dir.name.lowercase(Locale.US)
                if (keywords.any { name.contains(it) }) {
                    val loadFile = File(dir, "load")
                    if (isReadableNumber(loadFile)) loadFile else null
                } else {
                    null
                }
            }
        }.getOrNull()
    }

    private fun isReadableNumber(file: File): Boolean =
        file.canRead() && readPercentageFile(file) != null

    private fun readPercentageFile(file: File): Double? {
        return runCatching {
            val raw = file.readText().trim().replace("%", "").trim()
            val tokens = raw.split(AT_OR_WS_RE).filter { it.isNotEmpty() }
            if (tokens.isEmpty()) return null
            val first = tokens[0].toDoubleOrNull() ?: return null
            if (first < 0.0 || first > 100.0) {
                // Some Mali nodes report 0..255 or <busy> <total> pairs.
                val second = tokens.getOrNull(1)?.toDoubleOrNull()
                if (second != null && second > 0.0 && second >= first && !raw.contains("@")) {
                    return ((first / second) * 100.0).coerceIn(0.0, 100.0)
                }
                if (first in 0.0..255.0) {
                    return ((first / 255.0) * 100.0).coerceIn(0.0, 100.0)
                }
                return null
            }
            first.coerceIn(0.0, 100.0)
        }.getOrNull()
    }
}
