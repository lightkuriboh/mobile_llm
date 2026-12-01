package dev.localchat.mobile_llm_app

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.system.Os
import android.system.OsConstants
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale

/**
 * Low-overhead native system health telemetry sampler (`pocket/health`).
 *
 * Samples ONLY on demand (e.g. every 500 ms during an inference turn) with
 * cached sysfs probe paths and zero background polling threads:
 * - App RSS & peak HWM (`/proc/self/status`)
 * - Device RAM used / left / total (`ActivityManager.getMemoryInfo`)
 * - CPU utilization (`%`): prefers `/proc/stat` system delta when accessible,
 *   falling back cleanly to core-normalized process `/proc/self/stat` delta
 *   under Android SELinux.
 * - GPU utilization (`%`): read-only probe of Adreno (`kgsl-3d0`), Mali,
 *   PowerVR, and devfreq GPU nodes; returns `null` honestly when restricted.
 * - Google Pixel Tensor TPU/EdgeTPU (`%`): detects Pixel hardware + probes
 *   EdgeTPU/TPU sysfs/devfreq nodes read-only; returns `null` when restricted.
 * - Thermal status & battery temperature (`°C`).
 */
class SystemHealthMonitor(private val activity: Activity) {

    private var lastProcTicks: Long? = null
    private var lastWallMs: Long? = null
    private var lastSysTotal: Long? = null
    private var lastSysIdle: Long? = null
    private var lastKgslBusy: Long? = null
    private var lastKgslTotal: Long? = null

    private val clkTck: Long = runCatching {
        Os.sysconf(OsConstants._SC_CLK_TCK)
    }.getOrDefault(100L).coerceAtLeast(1L)

    private val cpuCores: Int = Runtime.getRuntime().availableProcessors().coerceAtLeast(1)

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
        deviceNodes.any { File(it).exists() } || discoverDevfreqDir(listOf("tpu", "edgetpu", "npu")) != null
    }

    private var gpuProbeInitialized = false
    private var gpuPercentFile: File? = null
    private var gpuBusyPairFile: File? = null
    private var gpuDevfreqDir: File? = null

    private var tpuProbeInitialized = false
    private var tpuPercentFile: File? = null
    private var tpuDevfreqDir: File? = null

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "pocket/health").setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "resetBaseline" -> {
                resetBaseline()
                result.success(null)
            }
            "sample" -> result.success(captureSample())
            else -> result.notImplemented()
        }
    }

    private fun resetBaseline() {
        lastProcTicks = readSelfCpuTicks()
        lastWallMs = SystemClock.elapsedRealtime()
        val sys = readSystemCpuTotals()
        lastSysTotal = sys?.first
        lastSysIdle = sys?.second
        lastKgslBusy = null
        lastKgslTotal = null
    }

    private fun captureSample(): Map<String, Any?> {
        var rssKb = 0L
        var hwmKb = 0L
        runCatching {
            File("/proc/self/status").forEachLine { line ->
                when {
                    line.startsWith("VmRSS:") -> rssKb = parseLeadingLong(line.substringAfter(':'))
                    line.startsWith("VmHWM:") -> hwmKb = parseLeadingLong(line.substringAfter(':'))
                }
            }
        }
        val am = activity.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val memInfo = ActivityManager.MemoryInfo()
        am.getMemoryInfo(memInfo)
        val totalRamMb = memInfo.totalMem / (1024.0 * 1024.0)
        val availRamMb = memInfo.availMem / (1024.0 * 1024.0)
        val usedRamMb = (totalRamMb - availRamMb).coerceAtLeast(0.0)

        val (cpuPercent, cpuSource) = readCpuPercent()
        val gpuPercent = readGpuPercent()
        val tpuPercent = if (isGooglePixel || pixelTpuDetected) readTpuPercent() else null

        val out = mutableMapOf<String, Any?>(
            "appRssMb" to (rssKb / 1024.0),
            "peakRssMb" to (hwmKb / 1024.0),
            "deviceUsedRamMb" to usedRamMb,
            "deviceAvailRamMb" to availRamMb,
            "deviceTotalRamMb" to totalRamMb,
            "cpuPercent" to cpuPercent,
            "cpuSource" to cpuSource,
            "gpuPercent" to gpuPercent,
            "tpuPercent" to tpuPercent,
            "isGooglePixel" to isGooglePixel,
            "pixelTpuDetected" to pixelTpuDetected,
            "thermalStatus" to readThermalStatus(),
        )
        readBatteryTempC()?.let { out["batteryTempC"] = it }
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
        }

        val nowMs = SystemClock.elapsedRealtime()
        val nowTicks = readSelfCpuTicks()
        val prevTicks = lastProcTicks
        val prevWall = lastWallMs
        lastProcTicks = nowTicks
        lastWallMs = nowMs
        if (nowTicks != null && prevTicks != null && prevWall != null) {
            val deltaWallMs = nowMs - prevWall
            val deltaTicks = (nowTicks - prevTicks).coerceAtLeast(0L)
            if (deltaWallMs > 0) {
                val cpuMs = (deltaTicks * 1000.0) / clkTck.toDouble()
                val pct = (cpuMs / (deltaWallMs.toDouble() * cpuCores.toDouble())) * 100.0
                return Pair(pct.coerceIn(0.0, 100.0), "process")
            }
        }
        return Pair(null, "process")
    }

    private fun readSelfCpuTicks(): Long? {
        return runCatching {
            val raw = File("/proc/self/stat").readText()
            val closeParen = raw.lastIndexOf(')')
            if (closeParen < 0) return null
            val fields = raw.substring(closeParen + 2).trim().split(Regex("\\s+"))
            // After ')': index 0 is state (field 3), so utime (field 14) is 11 and stime (field 15) is 12.
            if (fields.size < 13) return null
            val utime = fields[11].toLongOrNull() ?: return null
            val stime = fields[12].toLongOrNull() ?: return null
            utime + stime
        }.getOrNull()
    }

    private fun readSystemCpuTotals(): Pair<Long, Long>? {
        return runCatching {
            val line = File("/proc/stat").bufferedReader().use { it.readLine() } ?: return null
            if (!line.startsWith("cpu ")) return null
            val parts = line.substring(4).trim().split(Regex("\\s+")).mapNotNull { it.toLongOrNull() }
            if (parts.size < 4) return null
            val idle = parts[3] + (parts.getOrNull(4) ?: 0L)
            val total = parts.sum()
            Pair(total, idle)
        }.getOrNull()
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
                gpuDevfreqDir = discoverDevfreqDir(listOf("gpu", "mali", "kgsl", "pvr", "powervr"))
            }
        }

        gpuPercentFile?.let { file ->
            return readPercentageFile(file)
        }
        gpuBusyPairFile?.let { file ->
            return runCatching {
                val parts = file.readText().trim().split(Regex("\\s+")).mapNotNull { it.toLongOrNull() }
                if (parts.size < 2) return null
                val busy = parts[0]
                val total = parts[1]
                val prevB = lastKgslBusy
                val prevT = lastKgslTotal
                lastKgslBusy = busy
                lastKgslTotal = total
                if (prevB != null && prevT != null && total > prevT) {
                    (((busy - prevB).toDouble() / (total - prevT).toDouble()) * 100.0).coerceIn(0.0, 100.0)
                } else if (total > 0) {
                    ((busy.toDouble() / total.toDouble()) * 100.0).coerceIn(0.0, 100.0)
                } else {
                    null
                }
            }.getOrNull()
        }
        gpuDevfreqDir?.let { dir ->
            return readDevfreqUtilization(dir)
        }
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
                tpuDevfreqDir = discoverDevfreqDir(listOf("tpu", "edgetpu", "npu"))
            }
        }
        tpuPercentFile?.let { return readPercentageFile(it) }
        tpuDevfreqDir?.let { return readDevfreqUtilization(it) }
        return null
    }

    private fun discoverDevfreqDir(keywords: List<String>): File? {
        return runCatching {
            val base = File("/sys/class/devfreq")
            val entries = base.listFiles() ?: return null
            entries.firstOrNull { dir ->
                val name = dir.name.lowercase(Locale.US)
                keywords.any { name.contains(it) } &&
                    (File(dir, "load").canRead() ||
                        (File(dir, "cur_freq").canRead() && File(dir, "max_freq").canRead()))
            }
        }.getOrNull()
    }

    private fun readDevfreqUtilization(dir: File): Double? {
        val loadFile = File(dir, "load")
        if (loadFile.canRead()) {
            readPercentageFile(loadFile)?.let { return it }
        }
        return runCatching {
            val cur = parseLeadingLong(File(dir, "cur_freq").readText())
            val max = parseLeadingLong(File(dir, "max_freq").readText())
            if (max > 0) ((cur.toDouble() / max.toDouble()) * 100.0).coerceIn(0.0, 100.0) else null
        }.getOrNull()
    }

    private fun isReadableNumber(file: File): Boolean =
        file.canRead() && readPercentageFile(file) != null

    private fun readPercentageFile(file: File): Double? {
        return runCatching {
            val raw = file.readText().trim().replace("%", "").trim()
            val token = raw.split(Regex("[@\\s]+")).firstOrNull() ?: return null
            token.toDoubleOrNull()?.coerceIn(0.0, 100.0)
        }.getOrNull()
    }

    private fun parseLeadingLong(raw: String): Long =
        raw.trim().split(Regex("\\s+")).firstOrNull()?.toLongOrNull() ?: 0L

    private fun readThermalStatus(): String {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val pm = activity.getSystemService(Context.POWER_SERVICE) as PowerManager
                when (pm.currentThermalStatus) {
                    PowerManager.THERMAL_STATUS_NONE -> "NONE"
                    PowerManager.THERMAL_STATUS_LIGHT -> "LIGHT"
                    PowerManager.THERMAL_STATUS_MODERATE -> "MODERATE"
                    PowerManager.THERMAL_STATUS_SEVERE -> "SEVERE"
                    PowerManager.THERMAL_STATUS_CRITICAL -> "CRITICAL"
                    PowerManager.THERMAL_STATUS_EMERGENCY -> "EMERGENCY"
                    PowerManager.THERMAL_STATUS_SHUTDOWN -> "SHUTDOWN"
                    else -> "UNKNOWN"
                }
            } else {
                "UNSUPPORTED"
            }
        } catch (_: Exception) {
            "UNKNOWN"
        }
    }

    private fun readBatteryTempC(): Double? {
        return try {
            val intent = activity.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val tenths = intent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE)
            if (tenths != null && tenths != Int.MIN_VALUE && tenths > -500) tenths / 10.0 else null
        } catch (_: Exception) {
            null
        }
    }
}
